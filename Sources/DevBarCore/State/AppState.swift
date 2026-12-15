import Foundation
import Observation

public protocol ConfigurationStoring: Sendable {
    func load() async throws -> AppConfig
    func save(_ config: AppConfig) async throws
}

extension ConfigurationStore: ConfigurationStoring {}

public protocol ConfigurationLoadDiagnosing: Sendable {
    func loadResult() async throws -> ConfigurationLoadResult
}

extension ConfigurationStore: ConfigurationLoadDiagnosing {}

public protocol ProcessSupervising: Sendable {
    func stateUpdates() async -> AsyncStream<ServiceRuntime>
    func runtimeEvents() async -> AsyncStream<SupervisedServiceRuntimeEvent>
    func start(
        service: ServiceConfig,
        workspace: WorkspaceConfig,
        preferences: PreferencesConfig,
        preparation: WorktreePreparation?
    ) async
    func prepare(
        service: ServiceConfig,
        workspace: WorkspaceConfig,
        preferences: PreferencesConfig,
        preparation: WorktreePreparation
    ) async throws
    func stop(serviceID: UUID) async
    func startAll(workspace: WorkspaceConfig, preferences: PreferencesConfig) async
    func stopAll(workspaceID: UUID) async
}

extension ProcessSupervisor: ProcessSupervising {}

public extension ProcessSupervising {
    func start(service: ServiceConfig, workspace: WorkspaceConfig) async {
        await start(service: service, workspace: workspace, preferences: .default, preparation: nil)
    }

    func start(service: ServiceConfig, workspace: WorkspaceConfig, preferences: PreferencesConfig) async {
        await start(service: service, workspace: workspace, preferences: preferences, preparation: nil)
    }
}

public protocol LogWarningProviding: Sendable {
    func warnings() async -> [LogStoreWarning]
    func recordWorktreeLogPath(workspaceID: UUID, instanceID: UUID, path: String) async
    func worktreeLogPaths(in configuration: AppConfig) async -> [UUID: String]
}

public extension LogWarningProviding {
    func recordWorktreeLogPath(workspaceID: UUID, instanceID: UUID, path: String) async {}
    func worktreeLogPaths(in configuration: AppConfig) async -> [UUID: String] { [:] }
}

extension LogStore: LogWarningProviding {}

public protocol ShellEnvironmentRefreshing: Sendable {
    func refreshShellEnvironment(preferences: PreferencesConfig) async throws -> ZshResolution
}

extension ProcessSupervisor: ShellEnvironmentRefreshing {}

private actor LegacyShellEnvironmentRefresher: ShellEnvironmentRefreshing {
    private let provider: any ShellEnvironmentProviding

    init(provider: any ShellEnvironmentProviding) {
        self.provider = provider
    }

    func refreshShellEnvironment(preferences: PreferencesConfig) async throws -> ZshResolution {
        _ = try await provider.refresh()
        let requestedPath = preferences.shellPath.trimmingCharacters(in: .whitespacesAndNewlines)
        return ZshResolution(
            path: requestedPath.isEmpty ? "/bin/zsh" : requestedPath,
            source: requestedPath.isEmpty ? .fallback : .shellEnvironment,
            warning: nil
        )
    }
}

public enum AppAlertKind: Equatable, Sendable {
    case configurationRecovery
    case shellEnvironment
    case save
    case worktreeCleanup
}

public struct AppAlert: Equatable, Sendable, Identifiable {
    public let id: UUID
    public let kind: AppAlertKind
    public let message: String

    public init(id: UUID = UUID(), kind: AppAlertKind, message: String) {
        self.id = id
        self.kind = kind
        self.message = message
    }
}

public enum AppAggregateStatus: Equatable, Sendable {
    case neutral
    case working
    case ready
    case error
}

public enum QuitResult: Equatable, Sendable {
    case immediate
    case confirmationRequired([ServiceRuntime])
}

public enum ConfigurationEvent: Equatable, Sendable {
    case upsertWorkspace(WorkspaceConfig)
    case removeWorkspace(UUID)
    case reorderWorkspaces([UUID])
    case updatePreferences(PreferencesConfig)
    case setWorktreeOverride(workspaceID: UUID, path: String?, serviceID: UUID, value: WorktreeServiceOverride?)
    case removeWorktree(workspaceID: UUID, path: String)

    fileprivate func applying(to current: AppConfig) -> AppConfig? {
        var next = current
        switch self {
        case .upsertWorkspace(var workspace):
            if let index = next.workspaces.firstIndex(where: { $0.id == workspace.id }) {
                workspace.worktreeOverrides = next.workspaces[index].worktreeOverrides ?? workspace.worktreeOverrides
                workspace.worktreeRules = next.workspaces[index].worktreeRules ?? workspace.worktreeRules
                workspace.removeOrphanedWorktreeOverrides()
                next.workspaces[index] = workspace
            } else {
                next.workspaces.append(workspace)
            }
        case let .removeWorkspace(workspaceID):
            guard next.workspaces.contains(where: { $0.id == workspaceID }) else { return nil }
            next.workspaces.removeAll { $0.id == workspaceID }
        case let .reorderWorkspaces(ids):
            guard ids.count == next.workspaces.count,
                  Set(ids) == Set(next.workspaces.map(\.id))
            else { return nil }
            let byID = Dictionary(uniqueKeysWithValues: next.workspaces.map { ($0.id, $0) })
            next.workspaces = ids.compactMap { byID[$0] }
        case let .updatePreferences(preferences):
            next.preferences = preferences
        case let .setWorktreeOverride(workspaceID, path, serviceID, value):
            guard let index = next.workspaces.firstIndex(where: { $0.id == workspaceID }),
                  next.workspaces[index].services.contains(where: { $0.id == serviceID }) else { return nil }
            if let path {
                var overrides = next.workspaces[index].worktreeOverrides ?? [:]
                overrides[path, default: [:]][serviceID.uuidString] = value
                if overrides[path]?.isEmpty == true { overrides[path] = nil }
                next.workspaces[index].worktreeOverrides = overrides
            } else {
                var rules = next.workspaces[index].worktreeRules ?? [:]
                rules[serviceID.uuidString] = value
                next.workspaces[index].worktreeRules = rules
            }
        case let .removeWorktree(workspaceID, path):
            guard let index = next.workspaces.firstIndex(where: { $0.id == workspaceID }),
                  path != WorktreeTarget.canonical(next.workspaces[index].rootDirectory) else { return nil }
            next.workspaces[index].removeWorktreeOverride(at: path)
        }
        return next
    }
}

public enum ConfigurationEventError: Error, LocalizedError, Sendable {
    case staleTarget

    public var errorDescription: String? {
        switch self {
        case .staleTarget:
            "配置已发生变化，请重新执行本次操作。"
        }
    }
}

/// Main-actor composition root for app-facing state. Process and storage work remain in
/// their actors; this object only receives snapshots and translates them into UI decisions.
@MainActor
@Observable
public final class AppState {
    private struct PreparedServiceLaunch {
        let service: ServiceConfig
        let ports: Set<Int>
        let preparation: WorktreePreparation?
    }

    public private(set) var config: AppConfig = .empty
    public private(set) var serviceStates: [UUID: ServiceState] = [:]
    public private(set) var serviceStartedAt: [UUID: Date] = [:]
    public private(set) var serviceProcessGroups: [UUID: Int32] = [:]
    public private(set) var worktreeInstancePaths: [UUID: String] = [:]
    public private(set) var worktreeLogPaths: [UUID: String] = [:]
    public var knownWorktreeLogPaths: [UUID: String] {
        worktreeLogPaths.merging(worktreeInstancePaths) { _, path in path }
    }

    public func listeningPorts(for instanceID: UUID) -> [Int]? { portClaims[instanceID]?.sorted() }
    public private(set) var alert: AppAlert?
    public private(set) var logWarnings: [LogStoreWarning] = []
    public private(set) var isConfigurationReady = false
    public private(set) var isShellEnvironmentReady = false
    public private(set) var isShellEnvironmentRefreshing = false
    public private(set) var resolvedShellPath: String?

    public var isFirstLaunch: Bool { config.workspaces.isEmpty }
    public var hasActiveServices: Bool {
        serviceStates.values.contains(where: isActive)
    }

    public var configuredServiceStates: [ServiceState] {
        config.workspaces.flatMap { workspace in
            workspace.services.flatMap { service in
                let paths = Set(workspace.worktreeOverrides?.keys.map { $0 } ?? []).union(worktreeInstancePaths.values)
                let targets = paths.compactMap { path -> ServiceState? in
                    let instance = Self.instanceID(service.id, workspace: workspace, path: path)
                    return instance == service.id ? nil : serviceStates[instance]
                }
                return [serviceStates[service.id] ?? .stopped] + targets
            }
        }
    }

    public var aggregateStatus: AppAggregateStatus {
        let states = configuredServiceStates
        if configurationWarning != nil || !logWarnings.isEmpty || states.contains(where: isFailed) {
            return .error
        }
        if states.contains(where: isWorking) {
            return .working
        }
        if states.contains(where: isReady) {
            return .ready
        }
        return .neutral
    }

    private let configurationStore: any ConfigurationStoring
    private let supervisor: any ProcessSupervising
    private let shellEnvironmentRefresher: any ShellEnvironmentRefreshing
    private let logs: any LogWarningProviding
    private let worktreeSetupState: any WorktreeSetupStateStoring
    private let worktreeLogTrasher: (any WorktreeLogTrashing)?
    private let resolveHealthPort: @Sendable (HealthCheckConfig) async -> Int?
    private var configurationWarning: AppAlert?
    // These references are created and replaced only on the main actor. They are kept
    // outside Observation so `deinit` can synchronously cancel their streams in Swift 6.
    @ObservationIgnored nonisolated(unsafe) private var startupTask: Task<Void, Never>?
    @ObservationIgnored nonisolated(unsafe) private var stateSubscriptionTask: Task<Void, Never>?
    @ObservationIgnored nonisolated(unsafe) private var eventSubscriptionTask: Task<Void, Never>?
    @ObservationIgnored nonisolated(unsafe) private var shellRefreshTask: Task<ShellRefreshOutcome, Never>?
    @ObservationIgnored nonisolated(unsafe) private var configurationEventTail: Task<Void, Never>?
    @ObservationIgnored nonisolated(unsafe) private var worktreeReconciliationTask: Task<Void, Never>?
    private var configurationEventGeneration: UInt64 = 0
    private var lastFailedConfigurationEventGeneration: UInt64?
    private var portClaims: [UUID: Set<Int>] = [:]
    private var declaredPortOwners: Set<UUID> = []
    private struct PendingStart {
        let token: UUID
        let workspaceID: UUID
        var hasPortClaim = false
    }

    private var pendingStarts: [UUID: PendingStart] = [:]
    private var stopAllGeneration: UInt64 = 0
    private var restartingWorktrees: [UUID: UUID] = [:]
    private var restartPorts: [UUID: Set<Int>] = [:]
    private var startGateBusy = false
    private var startGateWaiters: [CheckedContinuation<Void, Never>] = []
    private var isReconcilingWorktrees = false

    public nonisolated static func instanceID(_ serviceID: UUID, workspace: WorkspaceConfig, path: String?) -> UUID {
        guard let path, path != WorktreeTarget.canonical(workspace.rootDirectory) else { return serviceID }
        return WorktreeTarget.instanceID(workspaceID: workspace.id, serviceID: serviceID, path: path)
    }

    public func worktreeTargets(for workspace: WorkspaceConfig) async -> [WorktreeTarget] {
        var targets = await WorktreeTarget.discover(workspace)
        let paths = Set(worktreeInstancePaths.values).subtracting(targets.map(\.path))
        for path in paths.sorted() where workspace.services.contains(where: { service in
            let id = WorktreeTarget.instanceID(workspaceID: workspace.id, serviceID: service.id, path: path)
            return worktreeInstancePaths[id] == path && (isActive(serviceStates[id] ?? .stopped) || portClaims[id] != nil)
        }) {
            targets.append(.unavailable(path: path))
        }
        return targets
    }

    public func knowsWorktreePath(_ path: String, in workspace: WorkspaceConfig) -> Bool {
        let paths = knownWorktreeLogPaths
        return workspace.services.contains { service in
            let id = WorktreeTarget.instanceID(workspaceID: workspace.id, serviceID: service.id, path: path)
            return paths[id] == path
        }
    }

    public func startWorktree(
        workspaceID: UUID,
        path: String,
        serviceID: UUID? = nil,
        port: Int? = nil
    ) async throws {
        try await withStartSerialization {
            try await self.startServices(
                workspaceID: workspaceID,
                path: path,
                serviceID: serviceID,
                launchPort: port
            )
        }
    }

    private func startServices(
        workspaceID: UUID, path: String?, serviceID: UUID?,
        restarting: UUID? = nil, checkedHealth: (HealthCheckConfig, Int?)? = nil,
        launchPort: Int? = nil
    ) async throws {
        guard let initial = config.workspaces.first(where: { $0.id == workspaceID }) else {
            throw WorktreeError.invalid("工作区已不可用。")
        }
        if launchPort != nil, serviceID == nil {
            throw WorktreeError.invalid("指定端口启动需要选择一个服务。")
        }
        let linked = path.map { $0 != WorktreeTarget.canonical(initial.rootDirectory) } ?? false
        let selected = initial.services.filter { service in
            let id = Self.instanceID(service.id, workspace: initial, path: path)
            let state = serviceStates[id] ?? .stopped
            if let serviceID { return service.id == serviceID && !isActive(state) }
            return service.includeInStartAll && state == .stopped
        }
        let token = UUID()
        var tickets: [UUID: UUID] = [:]
        for service in selected {
            let id = Self.instanceID(service.id, workspace: initial, path: path)
            if pendingStarts[id] != nil || portClaims[id] != nil { continue }
            guard restartingWorktrees[id] == nil || restartingWorktrees[id] == restarting else {
                throw WorktreeError.invalid("服务正在重启。")
            }
            tickets[service.id] = id
        }
        for id in tickets.values {
            pendingStarts[id] = PendingStart(token: token, workspaceID: workspaceID)
        }
        defer {
            for id in tickets.values where pendingStarts[id]?.token == token { cancelPendingStart(id) }
        }

        let generation = configurationEventGeneration
        await configurationEventTail?.value
        guard lastFailedConfigurationEventGeneration != generation, canStartServices() else {
            throw WorktreeError.invalid("服务配置或 Shell 环境不可用。")
        }
        guard let workspace = config.workspaces.first(where: { $0.id == workspaceID }),
              path == nil || initial.rootDirectory == workspace.rootDirectory,
              serviceID == nil || workspace.services.contains(where: { $0.id == serviceID }) else {
            throw WorktreeError.invalid("服务或运行目录已不可用。")
        }
        var execution = workspace
        if let path {
            if linked {
                try await requireWorktree(path, in: workspace)
                execution.rootDirectory = path
            } else if !WorktreeTarget.directoryExists(path) {
                throw WorktreeError.invalid("运行目录已不可用，请刷新后重试。")
            }
        }
        try validateMutualExclusionSelection(selected)

        let services = workspace.services.filter { service in
            guard let id = tickets[service.id], pendingStarts[id]?.token == token else { return false }
            return serviceID != nil || service.includeInStartAll
        }
        let targetInstances = Set(tickets.values)
        let groupConflicts = mutualExclusionConflicts(
            for: services,
            in: workspace,
            excluding: targetInstances
        )
        let groupConflictPorts = Set(groupConflicts.flatMap { portClaims[$0] ?? [] })
            .union(groupConflicts.flatMap { restartPorts[$0] ?? [] })
        var healthPorts: [UUID: Int] = [:]
        for service in services {
            guard let id = tickets[service.id], pendingStarts[id]?.token == token else { continue }
            if let path, linked {
                let health = resolvedWorktreeHealth(for: service, in: workspace, at: path)
                if let checkedHealth, checkedHealth.0 == health {
                    healthPorts[service.id] = checkedHealth.1
                } else {
                    healthPorts[service.id] = await resolveHealthPort(health)
                }
            } else if service.listeningPorts == nil {
                if let launchPort {
                    healthPorts[service.id] = launchPort
                } else {
                    healthPorts[service.id] = await resolveHealthPort(service.healthCheck)
                }
            }
        }
        try Task.checkCancellation()
        if let restarting, let serviceID {
            try requireRestart(restarting, instanceID: Self.instanceID(serviceID, workspace: workspace, path: path))
        }
        guard generation == configurationEventGeneration, canStartServices(),
              config.workspaces.first(where: { $0.id == workspaceID }) == workspace else {
            throw WorktreeError.invalid("配置有变化，请刷新后重试。")
        }

        let restartedID = restarting == nil ? nil : serviceID.flatMap { tickets[$0] }
        var claimed = claimedPorts(excluding: restartedID).subtracting(groupConflictPorts)
        var declaredPorts = Set(declaredPortOwners.flatMap { portClaims[$0] ?? [] })
            .union(restartPorts.values.flatMap { $0 })
            .subtracting(groupConflictPorts)
        var launches: [PreparedServiceLaunch] = []
        var issues: [String] = []
        let fixedWorktreePorts: Set<Int>
        if let path, linked {
            fixedWorktreePorts = Set(services.flatMap { service -> [Int] in
                guard let id = tickets[service.id], pendingStarts[id]?.token == token,
                      resolvedWorktreePortEnvironmentVariable(for: service, in: workspace, at: path) == nil else {
                    return []
                }
                return resolvedWorktreePorts(for: service, in: workspace, at: path)
            })
        } else {
            fixedWorktreePorts = []
        }
        for service in services {
            guard let id = tickets[service.id], pendingStarts[id]?.token == token else { continue }
            do {
                if let path, linked {
                    let launch = try prepareWorktreeService(service, id: id, workspace: workspace, path: path,
                                                            healthPort: healthPorts[service.id], claimed: claimed,
                                                            ownPorts: groupConflictPorts,
                                                            fixedBatchPorts: fixedWorktreePorts,
                                                            launchPort: launchPort)
                    claimed.formUnion(launch.ports)
                    launches.append(launch)
                } else {
                    let launch = try prepareDefaultService(
                        service,
                        healthPort: healthPorts[service.id],
                        claimed: claimed,
                        declaredPorts: declaredPorts,
                        ownPorts: groupConflictPorts,
                        launchPort: launchPort
                    )
                    claimed.formUnion(launch.ports)
                    if service.listeningPorts != nil || launchPort != nil {
                        declaredPorts.formUnion(launch.ports)
                    }
                    launches.append(launch)
                }
            } catch {
                issues.append("\(service.name)：\(error.localizedDescription)")
            }
        }
        guard issues.isEmpty else { throw WorktreeError.invalid(issues.joined(separator: "\n")) }
        try await switchMutualExclusionGroups(
            for: services,
            in: workspace,
            excluding: targetInstances
        )
        for launch in launches {
            let service = launch.service
            portClaims[service.id] = launch.ports
            if let path, linked { worktreeInstancePaths[service.id] = path }
            if linked || service.listeningPorts != nil { declaredPortOwners.insert(service.id) }
            pendingStarts[service.id]?.hasPortClaim = true
        }
        for launch in launches {
            let service = launch.service
            try Task.checkCancellation()
            guard pendingStarts[service.id]?.token == token else { continue }
            pendingStarts[service.id] = nil
            await supervisor.start(
                service: service,
                workspace: execution,
                preferences: config.preferences,
                preparation: launch.preparation
            )
            if let path, linked {
                await logs.recordWorktreeLogPath(workspaceID: workspaceID, instanceID: service.id, path: path)
            }
        }
        await refreshLogWarnings()
    }

    public func prepareWorktree(workspaceID: UUID, path: String, serviceID: UUID) async throws {
        try await withStartSerialization {
            try await self.prepareWorktreeUnserialized(
                workspaceID: workspaceID,
                path: path,
                serviceID: serviceID
            )
        }
    }

    private func prepareWorktreeUnserialized(workspaceID: UUID, path: String, serviceID: UUID) async throws {
        guard let initial = config.workspaces.first(where: { $0.id == workspaceID }) else {
            throw WorktreeError.invalid("工作区已不可用。")
        }
        let linkedPath = WorktreeTarget.canonical(path)
        guard linkedPath != WorktreeTarget.canonical(initial.rootDirectory) else {
            throw WorktreeError.invalid("仅 Worktree 支持手动准备。")
        }
        let generation = configurationEventGeneration
        await configurationEventTail?.value
        guard lastFailedConfigurationEventGeneration != generation, canStartServices() else {
            throw WorktreeError.invalid("服务配置或 Shell 环境不可用。")
        }
        guard let workspace = config.workspaces.first(where: { $0.id == workspaceID }),
              let service = workspace.services.first(where: { $0.id == serviceID }) else {
            throw WorktreeError.invalid("服务或运行目录已不可用。")
        }
        try await requireWorktree(linkedPath, in: workspace)
        let id = Self.instanceID(serviceID, workspace: workspace, path: linkedPath)
        guard !isActive(serviceStates[id] ?? .stopped) else {
            throw WorktreeError.invalid("服务正在运行或准备中。")
        }
        let value = workspace.worktreeRule(for: service.id, at: linkedPath)
        let relative = try resolvedWorktreeRelativeDirectory(service: service, value: value, workspace: workspace)
        let directory = WorktreeTarget.canonical(
            URL(fileURLWithPath: linkedPath).appendingPathComponent(relative).path
        )
        guard !relative.isEmpty, !relative.hasPrefix("/"), !relative.split(separator: "/").contains(".."),
              directory == linkedPath || directory.hasPrefix(linkedPath + "/"),
              WorktreeTarget.directoryExists(directory) else {
            throw WorktreeError.invalid("工作目录缺失或位于 Worktree 外：\(relative)")
        }
        guard let setupCommand = value?.effectiveSetupCommand else {
            throw WorktreeError.invalid("该服务未配置 Worktree 准备命令。")
        }
        guard generation == configurationEventGeneration, canStartServices() else {
            throw WorktreeError.invalid("配置有变化，请刷新后重试。")
        }
        let preparation = WorktreePreparation(
            workspaceID: workspace.id,
            worktreePath: linkedPath,
            workingDirectory: directory,
            command: setupCommand
        )
        let instance = ServiceConfig(
            id: id,
            name: service.name,
            workingDirectory: .relative(relative),
            command: value?.command ?? service.command,
            includeInStartAll: service.includeInStartAll,
            environment: service.environment + (value?.environment ?? []),
            healthCheck: value?.healthCheck ?? service.healthCheck,
            listeningPorts: nil,
            mutualExclusionGroup: service.mutualExclusionGroup,
            portEnvironmentVariable: service.portEnvironmentVariable
        )
        var execution = workspace
        execution.rootDirectory = linkedPath
        worktreeInstancePaths[id] = linkedPath
        await logs.recordWorktreeLogPath(workspaceID: workspaceID, instanceID: id, path: linkedPath)
        try await supervisor.prepare(
            service: instance,
            workspace: execution,
            preferences: config.preferences,
            preparation: preparation
        )
        await refreshLogWarnings()
    }

    public func restartWorktree(workspaceID: UUID, path: String, serviceID: UUID) async throws {
        try await withStartSerialization {
            try await self.restartWorktreeUnserialized(
                workspaceID: workspaceID,
                path: path,
                serviceID: serviceID
            )
        }
    }

    private func restartWorktreeUnserialized(workspaceID: UUID, path: String, serviceID: UUID) async throws {
        guard let workspace = config.workspaces.first(where: { $0.id == workspaceID }) else {
            throw WorktreeError.invalid("工作区已不可用。")
        }
        let id = Self.instanceID(serviceID, workspace: workspace, path: path)
        guard restartingWorktrees[id] == nil else {
            throw WorktreeError.invalid("该服务正在重启。")
        }
        let token = UUID()
        restartingWorktrees[id] = token
        defer {
            if restartingWorktrees[id] == token { cancelRestart(id) }
        }

        let generation = configurationEventGeneration
        await configurationEventTail?.value
        try requireRestart(token, instanceID: id)
        guard lastFailedConfigurationEventGeneration != generation, canStartServices(),
              let latest = config.workspaces.first(where: { $0.id == workspaceID }),
              latest.rootDirectory == workspace.rootDirectory, path != WorktreeTarget.canonical(latest.rootDirectory),
              let service = latest.services.first(where: { $0.id == serviceID }) else {
            throw WorktreeError.invalid("Worktree 服务已不可用。")
        }
        try await requireWorktree(path, in: latest)
        let health = resolvedWorktreeHealth(for: service, in: latest, at: path)
        let healthPort = await resolveHealthPort(health)
        try requireRestart(token, instanceID: id)
        guard generation == configurationEventGeneration, canStartServices() else {
            throw WorktreeError.invalid("配置有变化，请刷新后重试。")
        }
        let wasActive = isActive(serviceStates[id] ?? .stopped) || portClaims[id] != nil
        let prepared = try prepareWorktreeService(
            service, id: id, workspace: latest, path: path, healthPort: healthPort,
            claimed: claimedPorts(excluding: id), ownPorts: portClaims[id] ?? []
        )
        restartPorts[id] = prepared.ports
        cancelPendingStart(id)
        await supervisor.stop(serviceID: id)
        let timeout = config.preferences.sigintGraceSeconds + config.preferences.sigtermGraceSeconds + 10
        let deadline = ContinuousClock.now.advanced(by: .seconds(timeout))
        while portClaims[id] != nil || isActive(serviceStates[id] ?? .stopped) {
            try requireRestart(token, instanceID: id)
            guard ContinuousClock.now < deadline else { throw WorktreeError.invalid("等待服务停止超时。") }
            try await Task.sleep(for: .milliseconds(100))
        }
        try requireRestart(token, instanceID: id)
        if case .failed = serviceStates[id], wasActive {
            throw WorktreeError.invalid("旧进程停止失败。")
        }
        try await startServices(workspaceID: workspaceID, path: path, serviceID: serviceID,
                                restarting: token, checkedHealth: (health, healthPort))
    }

    private func requireWorktree(_ path: String, in workspace: WorkspaceConfig) async throws {
        let targets = await WorktreeTarget.discover(workspace)
        guard targets.contains(where: { $0.path == path && $0.available && !$0.isDefault }) else {
            throw WorktreeError.invalid("运行目录已不可用，请刷新后重试。")
        }
    }

    private func prepareWorktreeService(
        _ service: ServiceConfig, id: UUID, workspace: WorkspaceConfig, path: String,
        healthPort: Int?, claimed: Set<Int>, ownPorts: Set<Int> = [], fixedBatchPorts: Set<Int> = [],
        launchPort: Int? = nil
    ) throws -> PreparedServiceLaunch {
        let value = workspace.worktreeRule(for: service.id, at: path)
        let inheritedPorts = service.listeningPorts ?? healthPort.map { [$0] } ?? []
        var ports = Set(value?.ports ?? inheritedPorts)
        var health = value?.healthCheck ?? service.healthCheck
        var environment = value?.environment ?? []
        if let launchPort {
            guard (1...65535).contains(launchPort) else {
                throw WorktreeError.invalid("指定端口需在 1 到 65535 之间。")
            }
            let variable = value?.portEnvironmentVariable?.trimmingCharacters(in: .whitespacesAndNewlines)
                ?? service.effectivePortEnvironmentVariable
            guard variable.range(of: "^[A-Za-z_][A-Za-z0-9_]*$", options: .regularExpression) != nil else {
                throw WorktreeError.invalid("请为指定端口配置有效的环境变量名。")
            }
            ports = [launchPort]
            health = replacingLocalPort(in: health, with: launchPort) ?? health
            environment.removeAll { $0.key == variable }
            environment.append(EnvironmentEntry(key: variable, value: String(launchPort)))
            return try makeWorktreeLaunch(
                service: service,
                id: id,
                workspace: workspace,
                path: path,
                value: value,
                command: value?.command ?? service.command,
                environment: environment,
                health: health,
                ports: ports,
                claimed: claimed,
                ownPorts: ownPorts
            )
        }
        guard ports.allSatisfy({ (1...65535).contains($0) }),
              healthPort.map(ports.contains) ?? true else {
            throw WorktreeError.invalid("健康检查的本地端口必须包含在声明的端口中。")
        }
        if let variable = value?.portEnvironmentVariable {
            guard let preferred = value?.ports.first, value?.ports.count == 1,
                  variable.range(of: "^[A-Za-z_][A-Za-z0-9_]*$", options: .regularExpression) != nil else {
                throw WorktreeError.invalid("自动分配需要一个端口及有效的环境变量名。")
            }
            let candidates = [preferred] + ownPorts.sorted()
            let selected = (candidates + Array(49152...49279)).first {
                !claimed.contains($0) && !fixedBatchPorts.contains($0)
                    && (ownPorts.contains($0) || WorktreeTarget.portIsFree($0))
            }
            guard let selected else { throw WorktreeError.invalid("没有可分配的端口。") }
            ports = [selected]
            environment.removeAll { $0.key == variable }
            environment.append(EnvironmentEntry(key: variable, value: String(selected)))
            if healthPort == preferred {
                health = replacingLocalPort(in: health, with: selected) ?? health
            }
        }
        return try makeWorktreeLaunch(
            service: service,
            id: id,
            workspace: workspace,
            path: path,
            value: value,
            command: value?.command ?? service.command,
            environment: environment,
            health: health,
            ports: ports,
            claimed: claimed,
            ownPorts: ownPorts
        )
    }

    private func makeWorktreeLaunch(
        service: ServiceConfig,
        id: UUID,
        workspace: WorkspaceConfig,
        path: String,
        value: WorktreeServiceOverride?,
        command: String,
        environment: [EnvironmentEntry],
        health: HealthCheckConfig,
        ports: Set<Int>,
        claimed: Set<Int>,
        ownPorts: Set<Int>
    ) throws -> PreparedServiceLaunch {
        let conflicts = ports.sorted().filter {
            claimed.contains($0) || (!ownPorts.contains($0) && !WorktreeTarget.portIsFree($0))
        }
        guard conflicts.isEmpty else {
            throw WorktreeError.invalid("端口已占用 \(conflicts.map(String.init).joined(separator: ", "))。")
        }
        let relative = try resolvedWorktreeRelativeDirectory(service: service, value: value, workspace: workspace)
        let canonicalPath = WorktreeTarget.canonical(path)
        let directory = WorktreeTarget.canonical(
            URL(fileURLWithPath: canonicalPath).appendingPathComponent(relative).path
        )
        guard !relative.isEmpty, !relative.hasPrefix("/"), !relative.split(separator: "/").contains(".."),
              directory == canonicalPath || directory.hasPrefix(canonicalPath + "/"),
              WorktreeTarget.directoryExists(directory) else {
            throw WorktreeError.invalid("工作目录缺失或位于 Worktree 外：\(relative)")
        }
        let instance = ServiceConfig(
            id: id,
            name: service.name,
            workingDirectory: .relative(relative),
            command: command,
            includeInStartAll: service.includeInStartAll,
            environment: service.environment + environment,
            healthCheck: health,
            listeningPorts: ports.sorted(),
            mutualExclusionGroup: service.mutualExclusionGroup,
            portEnvironmentVariable: service.portEnvironmentVariable
        )
        let preparation = value?.effectiveSetupCommand.map { command in
            WorktreePreparation(
                workspaceID: workspace.id,
                worktreePath: canonicalPath,
                workingDirectory: directory,
                command: command
            )
        }
        return PreparedServiceLaunch(service: instance, ports: ports, preparation: preparation)
    }

    private func resolvedWorktreeRelativeDirectory(
        service: ServiceConfig,
        value: WorktreeServiceOverride?,
        workspace: WorkspaceConfig
    ) throws -> String {
        if let override = value?.relativeDirectory {
            return override
        }
        switch service.workingDirectory {
        case let .relative(directory):
            return directory
        case let .absolute(directory):
            let root = WorktreeTarget.canonical(workspace.rootDirectory)
            let original = WorktreeTarget.canonical(directory)
            if original == root {
                return "."
            }
            if original.hasPrefix(root + "/") {
                return String(original.dropFirst(root.count + 1))
            }
            throw WorktreeError.invalid("请填写 Worktree 内的相对工作目录。")
        }
    }

    private func prepareDefaultService(
        _ service: ServiceConfig,
        healthPort: Int?,
        claimed: Set<Int>,
        declaredPorts: Set<Int>,
        ownPorts: Set<Int>,
        launchPort: Int?
    ) throws -> PreparedServiceLaunch {
        guard let launchPort else {
            let ports = Set(service.listeningPorts ?? healthPort.map { [$0] } ?? [])
            guard ports.allSatisfy({ (1...65535).contains($0) }) else {
                throw WorktreeError.invalid("监听端口需在 1 到 65535 之间。")
            }
            let occupied = service.listeningPorts == nil ? declaredPorts : claimed
            let conflicts = ports.intersection(occupied)
            guard conflicts.isEmpty else {
                throw WorktreeError.invalid(
                    "端口 \(conflicts.sorted().map(String.init).joined(separator: ", ")) 已由 DevBar 中的其他实例使用。"
                )
            }
            if service.listeningPorts != nil {
                let occupied = ports.sorted().filter {
                    !ownPorts.contains($0) && !WorktreeTarget.portIsFree($0)
                }
                guard occupied.isEmpty else {
                    throw WorktreeError.invalid("端口已占用 \(occupied.map(String.init).joined(separator: ", "))。")
                }
            }
            return PreparedServiceLaunch(service: service, ports: ports, preparation: nil)
        }

        guard (1...65535).contains(launchPort) else {
            throw WorktreeError.invalid("指定端口需在 1 到 65535 之间。")
        }
        let variable = service.effectivePortEnvironmentVariable
        guard variable.range(of: "^[A-Za-z_][A-Za-z0-9_]*$", options: .regularExpression) != nil else {
            throw WorktreeError.invalid("请为指定端口配置有效的环境变量名。")
        }
        let occupied = claimed.contains(launchPort)
            || (!ownPorts.contains(launchPort) && !WorktreeTarget.portIsFree(launchPort))
        guard !occupied else {
            throw WorktreeError.invalid("端口已占用 \(launchPort)。")
        }
        var instance = service
        instance.environment = service.environment.filter { $0.key != variable }
            + [EnvironmentEntry(key: variable, value: String(launchPort))]
        instance.healthCheck = replacingLocalPort(in: service.healthCheck, with: launchPort) ?? service.healthCheck
        instance.listeningPorts = [launchPort]
        return PreparedServiceLaunch(service: instance, ports: [launchPort], preparation: nil)
    }

    private func replacingLocalPort(in health: HealthCheckConfig, with port: Int) -> HealthCheckConfig? {
        switch health {
        case .none:
            return nil
        case let .tcp(host, _):
            guard WorktreeTarget.localPort(health) != nil else {
                return nil
            }
            return .tcp(host: host, port: port)
        case let .http(url):
            guard WorktreeTarget.localPort(health) != nil else {
                return nil
            }
            var components = URLComponents(url: url, resolvingAgainstBaseURL: false)
            components?.port = port
            return components?.url.map { .http($0) }
        }
    }

    private func resolvedWorktreeHealth(
        for service: ServiceConfig,
        in workspace: WorkspaceConfig,
        at path: String
    ) -> HealthCheckConfig {
        workspace.worktreeRule(for: service.id, at: path)?.healthCheck ?? service.healthCheck
    }

    private func resolvedWorktreePorts(
        for service: ServiceConfig,
        in workspace: WorkspaceConfig,
        at path: String
    ) -> [Int] {
        workspace.worktreeRule(for: service.id, at: path)?.ports ?? service.listeningPorts ?? []
    }

    private func resolvedWorktreePortEnvironmentVariable(
        for service: ServiceConfig,
        in workspace: WorkspaceConfig,
        at path: String
    ) -> String? {
        workspace.worktreeRule(for: service.id, at: path)?.portEnvironmentVariable
    }

    private func validateMutualExclusionSelection(_ services: [ServiceConfig]) throws {
        var grouped: [String: [String]] = [:]
        for service in services {
            guard let group = service.effectiveMutualExclusionGroup else { continue }
            grouped[group, default: []].append(service.name)
        }
        for (group, members) in grouped where members.count > 1 {
            throw WorktreeError.invalid(
                "互斥组「\(group)」中的 \(members.joined(separator: "、")) 不能在同一批请求中同时启动。"
            )
        }
    }

    private func mutualExclusionConflicts(
        for services: [ServiceConfig],
        in workspace: WorkspaceConfig,
        excluding excluded: Set<UUID>
    ) -> Set<UUID> {
        let groups = Set(services.compactMap(\.effectiveMutualExclusionGroup))
        guard !groups.isEmpty else { return [] }
        let candidatePaths = Set((workspace.worktreeOverrides ?? [:]).keys)
            .union(worktreeInstancePaths.values)
            .union(worktreeLogPaths.values)
            .union([WorktreeTarget.canonical(workspace.rootDirectory)])
        var conflicts = Set<UUID>()
        for service in workspace.services {
            guard let group = service.effectiveMutualExclusionGroup, groups.contains(group) else { continue }
            for path in candidatePaths {
                let id = Self.instanceID(service.id, workspace: workspace, path: path)
                guard !excluded.contains(id) else { continue }
                if isActive(serviceStates[id] ?? .stopped)
                    || pendingStarts[id] != nil
                    || portClaims[id] != nil
                    || restartingWorktrees[id] != nil {
                    conflicts.insert(id)
                }
            }
        }
        return conflicts
    }

    private func switchMutualExclusionGroups(
        for services: [ServiceConfig],
        in workspace: WorkspaceConfig,
        excluding excluded: Set<UUID>
    ) async throws {
        let conflicts = mutualExclusionConflicts(for: services, in: workspace, excluding: excluded)
        guard !conflicts.isEmpty else { return }
        let previouslyActive = Set(conflicts.filter {
            isActive(serviceStates[$0] ?? .stopped) || portClaims[$0] != nil
        })
        for id in conflicts {
            cancelRestart(id)
            cancelPendingStart(id)
            await supervisor.stop(serviceID: id)
        }
        let timeout = config.preferences.sigintGraceSeconds + config.preferences.sigtermGraceSeconds + 10
        let deadline = ContinuousClock.now.advanced(by: .seconds(timeout))
        while conflicts.contains(where: {
            isActive(serviceStates[$0] ?? .stopped) || portClaims[$0] != nil
        }) {
            guard ContinuousClock.now < deadline else {
                throw WorktreeError.invalid("等待互斥组中的旧实例停止超时，本次启动已取消。")
            }
            try await Task.sleep(for: .milliseconds(100))
        }
        for id in conflicts where !isActive(serviceStates[id] ?? .stopped) {
            releasePortClaim(id)
            cancelRestart(id)
            cancelPendingStart(id)
        }
        let failedToStop = previouslyActive.contains {
            if case .failed = serviceStates[$0] ?? .stopped {
                return true
            }
            return isActive(serviceStates[$0] ?? .stopped)
        }
        guard !failedToStop else {
            throw WorktreeError.invalid("互斥组中的旧实例停止失败，本次启动已取消。")
        }
    }

    private func withStartSerialization<T>(
        _ operation: @escaping @MainActor () async throws -> T
    ) async throws -> T {
        await acquireStartGate()
        defer { releaseStartGate() }
        try Task.checkCancellation()
        return try await operation()
    }

    private func acquireStartGate() async {
        if !startGateBusy {
            startGateBusy = true
            return
        }
        await withCheckedContinuation { continuation in
            startGateWaiters.append(continuation)
        }
    }

    private func releaseStartGate() {
        if startGateWaiters.isEmpty {
            startGateBusy = false
        } else {
            startGateWaiters.removeFirst().resume()
        }
    }

    private func claimedPorts(excluding id: UUID?) -> Set<Int> {
        Set(portClaims.filter { $0.key != id }.values.flatMap { $0 })
            .union(restartPorts.filter { $0.key != id }.values.flatMap { $0 })
    }

    private func requireRestart(_ token: UUID, instanceID: UUID) throws {
        try Task.checkCancellation()
        guard restartingWorktrees[instanceID] == token else {
            throw WorktreeError.invalid("重启已取消。")
        }
    }

    private func cancelRestart(_ id: UUID) {
        restartingWorktrees[id] = nil
        restartPorts[id] = nil
    }

    private func cancelPendingStart(_ id: UUID) {
        if pendingStarts.removeValue(forKey: id)?.hasPortClaim == true { releasePortClaim(id) }
    }

    private var shellRefreshPreferenceKey: String?
    private var shellRefreshGeneration: UInt64 = 0
    private var preparedShellPreferenceKey: String?
    private var preparedShellResolution: ZshResolution?
    private var didStart = false

    public init(
        configurationStore: any ConfigurationStoring,
        supervisor: any ProcessSupervising,
        shellEnvironment: any ShellEnvironmentProviding,
        shellEnvironmentRefresher: (any ShellEnvironmentRefreshing)? = nil,
        logs: any LogWarningProviding,
        worktreeSetupState: any WorktreeSetupStateStoring = InMemoryWorktreeSetupStateStore(),
        worktreeLogTrasher: (any WorktreeLogTrashing)? = nil,
        startsImmediately: Bool = true,
        resolveHealthPort: @escaping @Sendable (HealthCheckConfig) async -> Int? = { health in
            await Task.detached { WorktreeTarget.localPort(health) }.value
        }
    ) {
        self.configurationStore = configurationStore
        self.supervisor = supervisor
        self.shellEnvironmentRefresher =
            shellEnvironmentRefresher
            ?? (supervisor as? any ShellEnvironmentRefreshing)
            ?? LegacyShellEnvironmentRefresher(provider: shellEnvironment)
        self.logs = logs
        self.worktreeSetupState = worktreeSetupState
        self.worktreeLogTrasher = worktreeLogTrasher
        self.resolveHealthPort = resolveHealthPort
        if startsImmediately {
            start()
        }
    }

    deinit {
        startupTask?.cancel()
        stateSubscriptionTask?.cancel()
        eventSubscriptionTask?.cancel()
        shellRefreshTask?.cancel()
        configurationEventTail?.cancel()
        worktreeReconciliationTask?.cancel()
    }

    /// Starts the one-time configuration load, shell-cache warmup, and actor streams.
    /// Calling it more than once is deliberately idempotent.
    public func start() {
        guard !didStart else { return }
        didStart = true
        subscribeToSupervisor()
        startupTask = Task { [weak self] in
            await self?.loadInitialConfiguration()
            if self?.isConfigurationReady == true {
                await self?.refreshShellEnvironment()
                await self?.reconcileRemovedWorktrees()
            }
            await self?.refreshLogWarnings()
        }
        worktreeReconciliationTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(5))
                guard !Task.isCancelled else { return }
                await self?.reconcileRemovedWorktrees()
            }
        }
    }

    @discardableResult
    public func startAll(workspaceID: UUID) async -> WorktreeError? {
        await startDefault(workspaceID: workspaceID, serviceID: nil)
    }

    /// Starts every configured service that opted into bulk start, across all workspaces.
    public func startAll() async {
        let generation = stopAllGeneration
        for workspaceID in config.workspaces.map(\.id) {
            guard generation == stopAllGeneration else { return }
            _ = await startAll(workspaceID: workspaceID)
        }
    }

    @discardableResult
    public func start(serviceID: UUID, workspaceID: UUID) async -> WorktreeError? {
        await startDefault(workspaceID: workspaceID, serviceID: serviceID)
    }

    @discardableResult
    public func start(serviceID: UUID, workspaceID: UUID, port: Int) async -> WorktreeError? {
        await startDefault(workspaceID: workspaceID, serviceID: serviceID, launchPort: port)
    }

    private func startDefault(workspaceID: UUID, serviceID: UUID?, launchPort: Int? = nil) async -> WorktreeError? {
        do {
            try await withStartSerialization {
                try await self.startServices(
                    workspaceID: workspaceID,
                    path: nil,
                    serviceID: serviceID,
                    launchPort: launchPort
                )
            }
            return nil
        } catch let error as WorktreeError {
            return error
        } catch {
            return .invalid(error.localizedDescription)
        }
    }

    public func stop(serviceID: UUID) async {
        await stopServices([serviceID])
    }

    public func stopServices(_ serviceIDs: [UUID]) async {
        for id in serviceIDs {
            cancelRestart(id)
            cancelPendingStart(id)
        }
        for id in serviceIDs { await supervisor.stop(serviceID: id) }
        await refreshLogWarnings()
    }

    public func stopAll(workspaceID: UUID) async {
        let pending = Set(pendingStarts.keys).union(restartingWorktrees.keys)
        for id in pending where (pendingStarts[id]?.workspaceID ?? workspaceContaining(serviceID: id)?.id) == workspaceID {
            cancelRestart(id)
            cancelPendingStart(id)
        }
        await supervisor.stopAll(workspaceID: workspaceID)
        await refreshLogWarnings()
    }

    /// Stops all supervised services without requiring the caller to coordinate workspaces.
    public func stopAll() async {
        stopAllGeneration &+= 1
        for id in Set(pendingStarts.keys).union(restartingWorktrees.keys) {
            cancelRestart(id)
            cancelPendingStart(id)
        }
        for workspace in config.workspaces {
            await stopAll(workspaceID: workspace.id)
        }
        await refreshLogWarnings()
    }

    public func save(_ newConfig: AppConfig) async {
        do {
            try await saveOrThrow(newConfig)
        } catch {
            // saveOrThrow has already published the user-facing AppAlert.
        }
    }

    /// Serializes user configuration events. Every event is applied to the latest
    /// committed snapshot, so an older UI snapshot can never overwrite a newer event.
    @discardableResult
    public func applyConfigurationEvent(
        _ event: ConfigurationEvent,
        prepare: @escaping @MainActor (_ current: AppConfig, _ proposed: AppConfig) async throws -> Void = { _, _ in }
    ) async throws -> AppConfig {
        try requireEditableWorkspaceRoot(for: event)
        let predecessor = configurationEventTail
        configurationEventGeneration &+= 1
        let generation = configurationEventGeneration
        let operation = Task { @MainActor [weak self] () throws -> AppConfig in
            await predecessor?.value
            guard let self else { throw CancellationError() }
            guard let proposed = event.applying(to: config) else {
                throw ConfigurationEventError.staleTarget
            }
            try requireEditableWorkspaceRoot(for: event)
            try await prepare(config, proposed)
            try await saveOrThrow(proposed)
            return config
        }
        configurationEventTail = Task { @MainActor [weak self] in
            do {
                _ = try await operation.value
            } catch {
                self?.lastFailedConfigurationEventGeneration = generation
            }
        }
        return try await operation.value
    }

    private func requireEditableWorkspaceRoot(for event: ConfigurationEvent) throws {
        if case let .upsertWorkspace(workspace) = event,
           let current = config.workspaces.first(where: { $0.id == workspace.id }),
           WorktreeTarget.canonical(current.rootDirectory) != WorktreeTarget.canonical(workspace.rootDirectory),
           isEditingLocked(workspaceID: workspace.id) {
            throw WorktreeError.invalid("请先停止此工作区的服务，再切换默认目录。")
        }
    }

    /// Persists and adopts a configuration as one main-actor operation. Settings uses
    /// the throwing form so a failed disk write can never be presented as a success.
    public func saveOrThrow(_ newConfig: AppConfig) async throws {
        let originalShellKey = normalizedShellPath(config.preferences.shellPath)
        let newShellKey = normalizedShellPath(newConfig.preferences.shellPath)
        let shellPathChanged = originalShellKey != newShellKey
        let shellPreparationRequired = shellPathChanged || !isShellEnvironmentReady
        if shellPreparationRequired, preparedShellPreferenceKey != newShellKey {
            guard await refreshShellEnvironment(preferences: newConfig.preferences) else {
                throw AppStateSaveError.shellEnvironmentUnavailable
            }
        }
        guard normalizedShellPath(config.preferences.shellPath) == originalShellKey else {
            let message = "Configuration changed while the shell environment was refreshing. Review the latest settings and save again."
            showAlert(.save, message)
            throw AppStateSaveError.configurationChanged
        }

        do {
            let logDirectoryChanged = config.preferences.logDirectory != newConfig.preferences.logDirectory
            try await configurationStore.save(newConfig)
            config = newConfig
            if logDirectoryChanged {
                worktreeLogPaths = await logs.worktreeLogPaths(in: newConfig)
            }
            isConfigurationReady = true
            configurationWarning = nil
            if alert?.kind == .configurationRecovery || alert?.kind == .save {
                alert = nil
            }
            if shellPathChanged {
                resolvedShellPath = preparedShellResolution?.path
                isShellEnvironmentReady = preparedShellPreferenceKey == newShellKey
                preparedShellPreferenceKey = nil
                preparedShellResolution = nil
                if !isShellEnvironmentReady {
                    showAlert(.shellEnvironment, "The saved shell environment is not ready. Refresh it before starting services.")
                }
            }
        } catch {
            showAlert(.save, error.localizedDescription)
            throw error
        }
    }

    /// UI-callable retry. Calls for the same preference share one refresh task; a result
    /// from an older shell preference can never overwrite a newer refresh.
    @discardableResult
    public func refreshShellEnvironment() async -> Bool {
        await refreshShellEnvironment(preferences: config.preferences)
    }

    /// Preferences uses this overload to validate and warm a draft zsh path before save.
    /// The current configuration is left unchanged; starts remain blocked while it runs.
    @discardableResult
    public func refreshShellEnvironment(preferences: PreferencesConfig) async -> Bool {
        let preferenceKey = normalizedShellPath(preferences.shellPath)
        let livePreferenceKey = normalizedShellPath(config.preferences.shellPath)
        let previousReady = isShellEnvironmentReady
        let previousResolvedPath = resolvedShellPath
        isShellEnvironmentReady = false
        isShellEnvironmentRefreshing = true

        let generation: UInt64
        let task: Task<ShellRefreshOutcome, Never>
        if let activeTask = shellRefreshTask, shellRefreshPreferenceKey == preferenceKey {
            generation = shellRefreshGeneration
            task = activeTask
        } else {
            shellRefreshTask?.cancel()
            shellRefreshGeneration &+= 1
            generation = shellRefreshGeneration
            shellRefreshPreferenceKey = preferenceKey
            let refresher = shellEnvironmentRefresher
            task = Task {
                do {
                    return .success(try await refresher.refreshShellEnvironment(preferences: preferences))
                } catch {
                    return .failure(error.localizedDescription)
                }
            }
            shellRefreshTask = task
        }

        let outcome = await task.value
        guard generation == shellRefreshGeneration else {
            return false
        }
        shellRefreshTask = nil
        shellRefreshPreferenceKey = nil
        isShellEnvironmentRefreshing = false

        switch outcome {
        case let .success(resolution):
            if preferenceKey == normalizedShellPath(config.preferences.shellPath) {
                resolvedShellPath = resolution.path
                isShellEnvironmentReady = true
            } else {
                preparedShellPreferenceKey = preferenceKey
                preparedShellResolution = resolution
                if livePreferenceKey == normalizedShellPath(config.preferences.shellPath) {
                    resolvedShellPath = previousResolvedPath
                    isShellEnvironmentReady = previousReady
                }
            }
            if alert?.kind == .shellEnvironment { alert = nil }
            return true
        case let .failure(message):
            preparedShellPreferenceKey = nil
            preparedShellResolution = nil
            if preferenceKey == normalizedShellPath(config.preferences.shellPath) {
                resolvedShellPath = nil
                isShellEnvironmentReady = false
            } else if livePreferenceKey == normalizedShellPath(config.preferences.shellPath) {
                resolvedShellPath = previousResolvedPath
                isShellEnvironmentReady = previousReady
            }
            showAlert(.shellEnvironment, message)
            return false
        }
    }

    public func isEditingLocked(workspaceID: UUID) -> Bool {
        serviceStates.contains { id, state in
            isActive(state) && workspaceContaining(serviceID: id)?.id == workspaceID
        } || declaredPortOwners.union(restartingWorktrees.keys).contains { workspaceContaining(serviceID: $0)?.id == workspaceID }
    }

    public func prepareToQuit() async -> QuitResult {
        let pending = Set(pendingStarts.keys).union(restartingWorktrees.keys)
        let active = Set(serviceStates.keys).union(pending).compactMap { serviceID -> ServiceRuntime? in
            guard let workspaceID = pendingStarts[serviceID]?.workspaceID ?? workspaceContaining(serviceID: serviceID)?.id else { return nil }
            let state = serviceStates[serviceID] ?? .stopped
            if isActive(state) { return ServiceRuntime(workspaceID: workspaceID, serviceID: serviceID, state: state) }
            guard pending.contains(serviceID) else { return nil }
            return ServiceRuntime(workspaceID: workspaceID, serviceID: serviceID,
                                  state: .starting(runID: restartingWorktrees[serviceID] ?? pendingStarts[serviceID]?.token ?? serviceID))
        }
        return active.isEmpty ? .immediate : .confirmationRequired(active.sorted { $0.serviceID.uuidString < $1.serviceID.uuidString })
    }

    private func loadInitialConfiguration() async {
        do {
            var recoveryWarning: AppAlert?
            if let diagnostics = configurationStore as? any ConfigurationLoadDiagnosing {
                let result = try await diagnostics.loadResult()
                config = result.configuration
                if case let .backup(preservedCorruptURL) = result.source {
                    recoveryWarning = AppAlert(
                        kind: .configurationRecovery,
                        message: "DevBar recovered configuration from config.json.bak and preserved the corrupt original at \(preservedCorruptURL.lastPathComponent)."
                    )
                }
            } else {
                config = try await configurationStore.load()
            }
            worktreeLogPaths = await logs.worktreeLogPaths(in: config)
            isConfigurationReady = true
            if let recoveryWarning {
                configurationWarning = recoveryWarning
                alert = recoveryWarning
            }
        } catch {
            config = .empty
            isConfigurationReady = false
            let warning = AppAlert(kind: .configurationRecovery, message: error.localizedDescription)
            configurationWarning = warning
            alert = warning
        }
    }

    public func reconcileRemovedWorktrees() async {
        guard isConfigurationReady, !isReconcilingWorktrees else { return }
        isReconcilingWorktrees = true
        defer { isReconcilingWorktrees = false }

        for workspace in config.workspaces {
            let snapshot = await WorktreeTarget.discoverSnapshot(workspace)
            guard let linkedPaths = snapshot.currentLinkedPaths else { continue }
            let defaultPath = WorktreeTarget.canonical(workspace.rootDirectory)
            let removedPaths = knownWorktreePaths(in: workspace)
                .subtracting(linkedPaths)
                .filter { $0 != defaultPath }
                .sorted()
            for path in removedPaths {
                guard !Task.isCancelled else { return }
                do {
                    try await withStartSerialization {
                        try await self.cleanRemovedWorktree(workspaceID: workspace.id, path: path)
                    }
                } catch {
                    showAlert(.worktreeCleanup, "Worktree 清理失败：\(error.localizedDescription)")
                }
            }
        }
    }

    private func knownWorktreePaths(in workspace: WorkspaceConfig) -> Set<String> {
        var paths = Set((workspace.worktreeOverrides ?? [:]).keys)
        for service in workspace.services {
            for (instanceID, path) in worktreeInstancePaths
            where instanceID == WorktreeTarget.instanceID(
                workspaceID: workspace.id,
                serviceID: service.id,
                path: path
            ) {
                paths.insert(path)
            }
            for (instanceID, path) in worktreeLogPaths
            where instanceID == WorktreeTarget.instanceID(
                workspaceID: workspace.id,
                serviceID: service.id,
                path: path
            ) {
                paths.insert(path)
            }
        }
        return paths
    }

    private func cleanRemovedWorktree(workspaceID: UUID, path: String) async throws {
        guard let workspace = config.workspaces.first(where: { $0.id == workspaceID }) else { return }
        let instanceIDs = workspace.services.map {
            WorktreeTarget.instanceID(workspaceID: workspaceID, serviceID: $0.id, path: path)
        }
        let previouslyActive = Set(instanceIDs.filter {
            isActive(serviceStates[$0] ?? .stopped) || portClaims[$0] != nil
        })
        for id in instanceIDs {
            cancelRestart(id)
            cancelPendingStart(id)
            await supervisor.stop(serviceID: id)
        }
        let timeout = config.preferences.sigintGraceSeconds + config.preferences.sigtermGraceSeconds + 10
        let deadline = ContinuousClock.now.advanced(by: .seconds(timeout))
        while instanceIDs.contains(where: {
            isActive(serviceStates[$0] ?? .stopped) || portClaims[$0] != nil
        }) {
            guard ContinuousClock.now < deadline else {
                throw WorktreeError.invalid("等待已移除 Worktree 的服务停止超时，配置已保留。")
            }
            try await Task.sleep(for: .milliseconds(100))
        }
        let failedToStop = previouslyActive.contains {
            if case .failed = serviceStates[$0] ?? .stopped {
                return true
            }
            return isActive(serviceStates[$0] ?? .stopped)
        }
        guard !failedToStop else {
            throw WorktreeError.invalid("已移除 Worktree 的服务停止失败，配置已保留。")
        }

        var movedLogFolders = 0
        do {
            _ = try await applyConfigurationEvent(.removeWorktree(workspaceID: workspaceID, path: path)) { baseline, _ in
                guard let trasher = self.worktreeLogTrasher else { return }
                let latestWorkspace = baseline.workspaces.first(where: { $0.id == workspaceID })
                movedLogFolders = try await trasher.trashWorktreeLogs(
                    workspaceID: workspaceID,
                    serviceIDs: latestWorkspace?.services.map(\.id) ?? [],
                    path: path,
                    configuration: baseline
                )
            }
        } catch {
            if movedLogFolders > 0 {
                throw WorktreeError.invalid(
                    "\(movedLogFolders) 个日志目录已移入废纸篓，但配置保存失败，可在废纸篓恢复。\(error.localizedDescription)"
                )
            }
            throw error
        }

        for id in instanceIDs {
            releasePortClaim(id)
            serviceStates[id] = nil
            serviceStartedAt[id] = nil
            serviceProcessGroups[id] = nil
            worktreeInstancePaths[id] = nil
            worktreeLogPaths[id] = nil
        }
        await worktreeSetupState.clear(workspaceID: workspaceID, worktreePath: path)
        await refreshLogWarnings()
    }

    private func subscribeToSupervisor() {
        stateSubscriptionTask = Task { [weak self, supervisor] in
            let stream = await supervisor.stateUpdates()
            for await runtime in stream {
                guard !Task.isCancelled else { return }
                self?.serviceStates[runtime.serviceID] = runtime.state
                self?.serviceStartedAt[runtime.serviceID] = runtime.startedAt
                switch runtime.state {
                case .stopped, .failed:
                    self?.releasePortClaim(runtime.serviceID)
                    self?.serviceProcessGroups[runtime.serviceID] = nil
                case .preparing, .starting, .running, .ready, .unready, .stopping:
                    break
                }
            }
        }
        eventSubscriptionTask = Task { [weak self, supervisor] in
            let stream = await supervisor.runtimeEvents()
            for await supervisedEvent in stream {
                guard !Task.isCancelled else { return }
                if case let .runner(.started(_, _, processGroupID)) = supervisedEvent.event {
                    self?.serviceProcessGroups[supervisedEvent.serviceID] = processGroupID
                }
                await self?.refreshLogWarnings()
            }
        }
    }

    private func refreshLogWarnings() async {
        logWarnings = await logs.warnings()
    }

    private func showAlert(_ kind: AppAlertKind, _ message: String) {
        alert = AppAlert(kind: kind, message: message)
    }

    private func canStartServices() -> Bool {
        guard isConfigurationReady else {
            showAlert(.configurationRecovery, "DevBar configuration is not available yet. Open Settings to repair it before starting services.")
            return false
        }
        guard isShellEnvironmentReady else {
            showAlert(.shellEnvironment, "Shell environment is unavailable. Refresh it in Settings before starting services.")
            return false
        }
        return true
    }

    private func normalizedShellPath(_ path: String) -> String {
        path.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private func workspaceContaining(serviceID: UUID) -> WorkspaceConfig? {
        config.workspaces.first { workspace in
            workspace.services.contains { service in
                service.id == serviceID || Set(workspace.worktreeOverrides?.keys.map { $0 } ?? [])
                    .union(worktreeInstancePaths[serviceID].map { [$0] } ?? []).contains { path in
                    Self.instanceID(service.id, workspace: workspace, path: path) == serviceID
                }
            }
        }
    }

    private func releasePortClaim(_ serviceID: UUID) {
        portClaims[serviceID] = nil
        declaredPortOwners.remove(serviceID)
    }

    private func isActive(_ state: ServiceState) -> Bool {
        switch state {
        case .preparing, .starting, .running, .ready, .unready, .stopping: return true
        case .stopped, .failed: return false
        }
    }

    private func isWorking(_ state: ServiceState) -> Bool {
        switch state {
        case .preparing, .starting, .unready, .stopping: return true
        case .stopped, .running, .ready, .failed: return false
        }
    }

    private func isReady(_ state: ServiceState) -> Bool {
        if case .running = state { return true }
        if case .ready = state { return true }
        return false
    }

    private func isFailed(_ state: ServiceState) -> Bool {
        if case .failed = state { return true }
        return false
    }
}

private enum ShellRefreshOutcome: Sendable {
    case success(ZshResolution)
    case failure(String)
}

public enum AppStateSaveError: Error, Equatable, Sendable, LocalizedError {
    case shellEnvironmentUnavailable
    case configurationChanged

    public var errorDescription: String? {
        switch self {
        case .shellEnvironmentUnavailable:
            "The selected shell environment is unavailable. Refresh it and try again."
        case .configurationChanged:
            "The configuration changed while saving. Review the latest settings and try again."
        }
    }
}
