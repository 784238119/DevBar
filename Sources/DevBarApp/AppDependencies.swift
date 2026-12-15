import AppKit
import DevBarCore
import Foundation
import Observation

@MainActor
struct AppDependencies {
    let appState: AppState
    let paths: AppPaths
    let logStore: LogStore
    let mcpService: MCPServiceController?
    let deletionCoordinator: DeletionCoordinator
    let logWindowSelection: LogWindowSelection

    static func live() -> AppDependencies {
        let paths = AppPaths()
        let configurationStore = ConfigurationStore(paths: paths)
        let logs = LogStore(paths: paths)
        let setupState = WorktreeSetupStateStore(paths: paths)
        let supervisor = ProcessSupervisor(logStore: logs, setupState: setupState)
        let shell = ShellEnvironmentProvider(zshPath: "/bin/zsh")
        let deletionCoordinator = DeletionCoordinator(
            paths: paths,
            configurationStore: configurationStore
        )
        let appState = AppState(
            configurationStore: configurationStore,
            supervisor: supervisor,
            shellEnvironment: shell,
            logs: logs,
            worktreeSetupState: setupState,
            worktreeLogTrasher: deletionCoordinator
        )
        return AppDependencies(
            appState: appState,
            paths: paths,
            logStore: logs,
            mcpService: MCPServiceController(appState: appState, supervisor: supervisor, logStore: logs),
            deletionCoordinator: deletionCoordinator,
            logWindowSelection: LogWindowSelection()
        )
    }

    /// UI tests are deliberately independent from real configuration, Runner helpers,
    /// and the user's shell files.
    static func uiTesting(configuration: AppConfig, applicationSupportRoot: URL) -> AppDependencies {
        let paths = AppPaths(applicationSupport: applicationSupportRoot)
        let configurationStore = InMemoryConfigurationStore(configuration: configuration)
        let logs = LogStore(paths: paths)
        let setupState = InMemoryWorktreeSetupStateStore()
        let supervisor = UITestProcessSupervisor()
        let shell = StaticShellEnvironment()
        let deletionCoordinator = DeletionCoordinator(
            paths: paths,
            configurationStore: configurationStore
        )
        return AppDependencies(
            appState: AppState(
                configurationStore: configurationStore,
                supervisor: supervisor,
                shellEnvironment: shell,
                logs: logs,
                worktreeSetupState: setupState,
                worktreeLogTrasher: deletionCoordinator
            ),
            paths: paths,
            logStore: logs,
            mcpService: nil,
            deletionCoordinator: deletionCoordinator,
            logWindowSelection: LogWindowSelection()
        )
    }

    func makeSettingsViewModel(
        directoryPicker: (any DirectoryPicking)? = nil
    ) -> SettingsViewModel {
        SettingsViewModel(
            configuration: appState.config,
            directoryPicker: directoryPicker,
            workspaceLocked: { [appState] workspaceID in
                appState.isEditingLocked(workspaceID: workspaceID)
            },
            logDirectoryLocked: { [appState] in
                appState.hasActiveServices
            },
            mcpPortLocked: { [mcpService] in
                mcpService?.isRunning == true || mcpService?.isStarting == true
            },
            commit: { [appState, deletionCoordinator] event in
                var movedLogFolders = 0
                do {
                    return try await appState.applyConfigurationEvent(event) { baseline, draft in
                        movedLogFolders = try await deletionCoordinator.prepareConfigurationChanges(
                            from: baseline,
                            to: draft
                        )
                    }
                } catch {
                    if movedLogFolders > 0 {
                        throw SettingsCommitError.configurationSaveFailedAfterTrash(
                            recoverableItemCount: movedLogFolders,
                            message: error.localizedDescription
                        )
                    }
                    throw error
                }
            },
            refreshShell: { [appState] shellPath in
                var preferences = appState.config.preferences
                preferences.shellPath = shellPath
                guard await appState.refreshShellEnvironment(preferences: preferences) else {
                    throw AppStateSaveError.shellEnvironmentUnavailable
                }
            }
        )
    }

    func makeLogViewModel(selectedServiceID: UUID? = nil) -> LogViewModel {
        LogViewModel(
            services: LogServiceDescriptor.all(in: appState.config, worktreeInstancePaths: appState.knownWorktreeLogPaths),
            selectedServiceID: selectedServiceID,
            store: logStore,
            maximumEntries: appState.config.preferences.logViewerEntryLimit,
            openDirectory: { [appState, paths] service in
                let directory = paths.logsRootURL(for: appState.config.preferences)
                    .appendingPathComponent(service.workspaceID.uuidString.lowercased(), isDirectory: true)
                    .appendingPathComponent(service.serviceID.uuidString.lowercased(), isDirectory: true)
                NSWorkspace.shared.activateFileViewerSelecting([directory])
            },
            deleteHistory: { [appState, deletionCoordinator, logStore, paths] service in
                guard !Self.isActive(appState.serviceStates[service.serviceID] ?? .stopped) else {
                    throw LogHistoryActionError.serviceIsRunning
                }
                _ = try await deletionCoordinator.trashLogs(
                    for: .service(workspaceID: service.workspaceID, serviceID: service.serviceID),
                    logsRootURL: paths.logsRootURL(for: appState.config.preferences)
                )
                await logStore.forgetHistory(serviceID: service.serviceID)
            }
        )
    }

    private static func isActive(_ state: ServiceState) -> Bool {
        switch state {
        case .preparing, .starting, .running, .ready, .unready, .stopping: true
        case .stopped, .failed: false
        }
    }
}

/// Keeps the requested log service independent of SwiftUI Window scene creation.
/// A `Window` can be materialized before the menu-bar action's value propagates,
/// so the scene reads this shared observable selection when it becomes visible.
@MainActor
@Observable
final class LogWindowSelection {
    var serviceID: UUID?
}

private enum LogHistoryActionError: Error, LocalizedError {
    case serviceIsRunning

    var errorDescription: String? {
        "请先停止服务，再删除磁盘日志。"
    }
}

private enum SettingsCommitError: Error, LocalizedError {
    case configurationSaveFailedAfterTrash(recoverableItemCount: Int, message: String)

    var errorDescription: String? {
        switch self {
        case let .configurationSaveFailedAfterTrash(count, message):
            "配置未保存；\(count) 个日志目录已移入废纸篓，可恢复后重试。\(message)"
        }
    }
}

private actor InMemoryConfigurationStore: ConfigurationStoring, ConfigurationPersisting {
    private var configuration: AppConfig

    init(configuration: AppConfig) {
        self.configuration = configuration
    }

    func load() -> AppConfig { configuration }

    func save(_ config: AppConfig) {
        configuration = config
    }

    func persist(_ configuration: AppConfig) {
        self.configuration = configuration
    }
}

private actor StaticShellEnvironment: ShellEnvironmentProviding {
    func cachedOrRefresh() -> [String: String] { [:] }

    func refresh() -> [String: String] { [:] }
}

private actor UITestProcessSupervisor: ProcessSupervising {
    private var runningWorkspaces: [UUID: UUID] = [:]
    private var stateContinuations: [UUID: AsyncStream<ServiceRuntime>.Continuation] = [:]
    private var eventContinuations: [UUID: AsyncStream<SupervisedServiceRuntimeEvent>.Continuation] = [:]

    func stateUpdates() -> AsyncStream<ServiceRuntime> {
        let id = UUID()
        return AsyncStream { continuation in
            stateContinuations[id] = continuation
            continuation.onTermination = { [weak self] _ in
                Task { await self?.removeStateContinuation(id) }
            }
        }
    }

    func runtimeEvents() -> AsyncStream<SupervisedServiceRuntimeEvent> {
        let id = UUID()
        return AsyncStream { continuation in
            eventContinuations[id] = continuation
            continuation.onTermination = { [weak self] _ in
                Task { await self?.removeEventContinuation(id) }
            }
        }
    }

    func start(
        service: ServiceConfig,
        workspace: WorkspaceConfig,
        preferences _: PreferencesConfig,
        preparation _: WorktreePreparation?
    ) {
        runningWorkspaces[service.id] = workspace.id
        emit(.init(workspaceID: workspace.id, serviceID: service.id, state: .running(runID: UUID())))
    }

    func prepare(
        service: ServiceConfig,
        workspace: WorkspaceConfig,
        preferences _: PreferencesConfig,
        preparation _: WorktreePreparation
    ) async throws {}

    func stop(serviceID: UUID) {
        guard let workspaceID = runningWorkspaces.removeValue(forKey: serviceID) else { return }
        emit(.init(workspaceID: workspaceID, serviceID: serviceID, state: .stopped))
    }

    func startAll(workspace: WorkspaceConfig, preferences _: PreferencesConfig) {
        for service in workspace.services where service.includeInStartAll {
            runningWorkspaces[service.id] = workspace.id
            emit(.init(workspaceID: workspace.id, serviceID: service.id, state: .running(runID: UUID())))
        }
    }

    func stopAll(workspaceID: UUID) {
        for serviceID in runningWorkspaces.filter({ $0.value == workspaceID }).keys {
            stop(serviceID: serviceID)
        }
    }

    private func emit(_ runtime: ServiceRuntime) {
        for continuation in stateContinuations.values { continuation.yield(runtime) }
    }

    private func removeStateContinuation(_ id: UUID) {
        stateContinuations[id] = nil
    }

    private func removeEventContinuation(_ id: UUID) {
        eventContinuations[id] = nil
    }
}
