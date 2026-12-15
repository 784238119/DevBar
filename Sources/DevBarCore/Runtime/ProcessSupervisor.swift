import Foundation

public protocol ZshResolving {
    func resolve(environment: [String: String]) throws -> ZshResolution
}

extension ZshResolver: ZshResolving {}

public protocol ShellEnvironmentProviding: Sendable {
    func cachedOrRefresh() async throws -> [String: String]
    func refresh() async throws -> [String: String]
}

extension ShellEnvironmentProvider: ShellEnvironmentProviding {}

public extension ShellEnvironmentProviding {
    func refresh() async throws -> [String: String] {
        try await cachedOrRefresh()
    }
}

public protocol ServiceLogStoring: Sendable {
    func configure(logDirectory: String, logFileSizeMiB: Int, fileCount: Int, retentionDays: Int) async throws
    func prepare(workspaceID: UUID, serviceID: UUID) async throws
    func append(
        data: Data,
        stream: LogStream,
        workspaceID: UUID,
        serviceID: UUID,
        runID: UUID
    ) async
    func finishStream(
        stream: LogStream,
        workspaceID: UUID,
        serviceID: UUID,
        runID: UUID
    ) async
}

extension LogStore: ServiceLogStoring {}

public protocol ShellEnvironmentProvidingFactory: Sendable {
    func makeProvider(zshPath: String) -> any ShellEnvironmentProviding
}

public struct DefaultShellEnvironmentProviderFactory: ShellEnvironmentProvidingFactory {
    public init() {}

    public func makeProvider(zshPath: String) -> any ShellEnvironmentProviding {
        ShellEnvironmentProvider(zshPath: zshPath)
    }
}

/// Coordinates service state without owning presentation. Every state transition occurs on this
/// actor and is tagged with a fresh run ID, so delayed Runner output cannot affect a restart.
public actor ProcessSupervisor {
    private let runner: any RunnerControlling
    private let zshResolver: any ZshResolving
    private let environmentProviderFactory: any ShellEnvironmentProvidingFactory
    private let logStore: (any ServiceLogStoring)?
    private let setupState: any WorktreeSetupStateStoring
    private let healthChecker: HealthChecker
    private let noneRunningDelay: Duration
    private let fileManager: FileManager

    private struct ServiceLaunchContext {
        let service: ServiceConfig
    }

    private struct PendingServiceSetup {
        let workspaceID: UUID
        let attemptRunID: UUID
        let preparation: WorktreePreparation
        let workingDirectory: String
        let zshPath: String
        let environment: [String: String]
        let preferences: PreferencesConfig
        let force: Bool
        let launch: ServiceLaunchContext?
    }

    private var providersByZshPath: [String: any ShellEnvironmentProviding] = [:]
    private var runtimes: [UUID: ServiceRuntime] = [:]
    private var startTimes: [UUID: Date] = [:]
    private var runIDs: [UUID: UUID] = [:]
    private var stateContinuations: [UUID: AsyncStream<ServiceRuntime>.Continuation] = [:]
    private var eventContinuations: [UUID: AsyncStream<SupervisedServiceRuntimeEvent>.Continuation] = [:]
    private var runnerStartedRuns: [UUID: UUID] = [:]
    private var noneHealthTasks: [UUID: Task<Void, Never>] = [:]
    private var healthConfigs: [UUID: (runID: UUID, config: HealthCheckConfig)] = [:]
    private var pendingSetups: [UUID: PendingServiceSetup] = [:]
    private var manualSetupContinuations: [UUID: CheckedContinuation<Result<Void, WorktreeError>, Never>] = [:]
    private var setupLocks: [String: UUID] = [:]
    private var setupWaiters: [String: [(token: UUID, continuation: CheckedContinuation<Void, Never>)]] = [:]

    public init(
        runner: any RunnerControlling = RunnerClient(),
        zshResolver: any ZshResolving = ZshResolver(),
        environmentProviderFactory: any ShellEnvironmentProvidingFactory = DefaultShellEnvironmentProviderFactory(),
        logStore: (any ServiceLogStoring)? = nil,
        setupState: any WorktreeSetupStateStoring = InMemoryWorktreeSetupStateStore(),
        healthChecker: HealthChecker = HealthChecker(),
        noneRunningDelay: Duration = .seconds(1),
        fileManager: FileManager = .default
    ) {
        self.runner = runner
        self.zshResolver = zshResolver
        self.environmentProviderFactory = environmentProviderFactory
        self.logStore = logStore
        self.setupState = setupState
        self.healthChecker = healthChecker
        self.noneRunningDelay = noneRunningDelay
        self.fileManager = fileManager
    }

    public func state(for serviceID: UUID) -> ServiceState {
        runtimes[serviceID]?.state ?? .stopped
    }

    public func runtime(for serviceID: UUID) -> ServiceRuntime? {
        runtimes[serviceID]
    }

    public func stateUpdates() -> AsyncStream<ServiceRuntime> {
        let subscriberID = UUID()
        return AsyncStream { continuation in
            stateContinuations[subscriberID] = continuation
            continuation.onTermination = { [weak self] _ in
                Task { await self?.removeStateContinuation(subscriberID) }
            }
        }
    }

    public func runtimeEvents() -> AsyncStream<SupervisedServiceRuntimeEvent> {
        let subscriberID = UUID()
        return AsyncStream { continuation in
            eventContinuations[subscriberID] = continuation
            continuation.onTermination = { [weak self] _ in
                Task { await self?.removeEventContinuation(subscriberID) }
            }
        }
    }

    public func start(service: ServiceConfig, workspace: WorkspaceConfig) async {
        await start(service: service, workspace: workspace, preferences: .default, preparation: nil)
    }

    public func start(service: ServiceConfig, workspace: WorkspaceConfig, preferences: PreferencesConfig) async {
        await start(service: service, workspace: workspace, preferences: preferences, preparation: nil)
    }

    public func start(
        service: ServiceConfig,
        workspace: WorkspaceConfig,
        preferences: PreferencesConfig,
        preparation: WorktreePreparation?
    ) async {
        let serviceID = service.id
        switch state(for: serviceID) {
        case .stopped, .failed:
            break
        case .preparing, .starting, .running, .ready, .unready, .stopping:
            return
        }

        let runID = UUID()
        runIDs[serviceID] = runID
        startTimes[serviceID] = Date()
        setRuntime(.init(workspaceID: workspace.id, serviceID: serviceID, state: .starting(runID: runID)))

        let workingDirectory: String
        do {
            workingDirectory = try resolveWorkingDirectory(service: service, workspace: workspace)
        } catch {
            fail(serviceID: serviceID, runID: runID, failure: .invalidWorkingDirectory(error.localizedDescription))
            return
        }

        let zsh: ZshResolution
        do {
            zsh = try resolveZsh(preferences: preferences)
        } catch {
            fail(serviceID: serviceID, runID: runID, failure: .zshResolution(error.localizedDescription))
            return
        }

        let capturedEnvironment: [String: String]
        do {
            let provider = provider(for: zsh.path)
            capturedEnvironment = try await provider.cachedOrRefresh()
        } catch {
            fail(serviceID: serviceID, runID: runID, failure: .environmentCapture(error.localizedDescription))
            return
        }

        guard isCurrentRun(runID, for: serviceID, expected: .starting) else { return }
        do {
            try await logStore?.configure(
                logDirectory: preferences.logDirectory,
                logFileSizeMiB: preferences.logFileSizeMiB,
                fileCount: preferences.logFileCount,
                retentionDays: preferences.logRetentionDays
            )
            try await logStore?.prepare(workspaceID: workspace.id, serviceID: serviceID)
        } catch {
            fail(serviceID: serviceID, runID: runID, failure: .logInitialization(error.localizedDescription))
            return
        }
        guard isCurrentRun(runID, for: serviceID, expected: .starting) else { return }

        let environment = EnvironmentMerger.merge(
            captured: capturedEnvironment,
            workspace: workspace.environment,
            service: service.environment
        )

        if let preparation {
            let alreadyPrepared = await setupState.isPrepared(
                scopeID: preparation.scopeID,
                fingerprint: preparation.fingerprint
            )
            guard isCurrentRun(runID, for: serviceID, expected: .starting) else { return }
            if !alreadyPrepared {
                pendingSetups[serviceID] = PendingServiceSetup(
                    workspaceID: workspace.id,
                    attemptRunID: runID,
                    preparation: preparation,
                    workingDirectory: workingDirectory,
                    zshPath: zsh.path,
                    environment: environment,
                    preferences: preferences,
                    force: false,
                    launch: ServiceLaunchContext(service: service)
                )
                setRuntime(.init(workspaceID: workspace.id, serviceID: serviceID, state: .preparing(runID: runID)))
                Task { [weak self] in
                    await self?.beginSetup(serviceID: serviceID, attemptRunID: runID)
                }
                return
            }
        }

        healthConfigs[serviceID] = (runID, service.healthCheck)
        let request = RunnerLaunchRequest(
            runID: runID,
            zshPath: zsh.path,
            command: service.command,
            workingDirectory: workingDirectory,
            environment: environment,
            sigintGraceSeconds: preferences.sigintGraceSeconds,
            sigtermGraceSeconds: preferences.sigtermGraceSeconds
        )

        do {
            let stream = try await runner.launch(request)
            guard isCurrentRun(runID, for: serviceID, expected: .starting) else {
                // Stop a Runner that finished launching while a user cancellation was processed.
                try? await runner.stop(runID: runID)
                return
            }
            consume(stream, workspaceID: workspace.id, serviceID: serviceID, runID: runID)
        } catch {
            fail(serviceID: serviceID, runID: runID, failure: .runnerLaunch(error.localizedDescription))
        }
    }

    public func prepare(
        service: ServiceConfig,
        workspace: WorkspaceConfig,
        preferences: PreferencesConfig,
        preparation: WorktreePreparation
    ) async throws {
        let serviceID = service.id
        switch state(for: serviceID) {
        case .stopped, .failed:
            break
        case .preparing, .starting, .running, .ready, .unready, .stopping:
            throw WorktreeError.invalid("服务正在运行或准备中。")
        }
        guard pendingSetups[serviceID] == nil, manualSetupContinuations[serviceID] == nil else {
            throw WorktreeError.invalid("服务正在准备中。")
        }

        let runID = UUID()
        runIDs[serviceID] = runID
        startTimes[serviceID] = Date()
        setRuntime(.init(workspaceID: workspace.id, serviceID: serviceID, state: .preparing(runID: runID)))

        let workingDirectory: String
        do {
            workingDirectory = try resolveWorkingDirectory(service: service, workspace: workspace)
        } catch {
            fail(serviceID: serviceID, runID: runID, failure: .invalidWorkingDirectory(error.localizedDescription))
            throw WorktreeError.invalid(error.localizedDescription)
        }

        let zsh: ZshResolution
        do {
            zsh = try resolveZsh(preferences: preferences)
        } catch {
            fail(serviceID: serviceID, runID: runID, failure: .zshResolution(error.localizedDescription))
            throw WorktreeError.invalid(error.localizedDescription)
        }

        let capturedEnvironment: [String: String]
        do {
            let provider = provider(for: zsh.path)
            capturedEnvironment = try await provider.cachedOrRefresh()
        } catch {
            fail(serviceID: serviceID, runID: runID, failure: .environmentCapture(error.localizedDescription))
            throw WorktreeError.invalid(error.localizedDescription)
        }

        guard isCurrentRun(runID, for: serviceID, expected: .preparing) else {
            throw WorktreeError.invalid("Worktree 准备已取消。")
        }
        do {
            try await logStore?.configure(
                logDirectory: preferences.logDirectory,
                logFileSizeMiB: preferences.logFileSizeMiB,
                fileCount: preferences.logFileCount,
                retentionDays: preferences.logRetentionDays
            )
            try await logStore?.prepare(workspaceID: workspace.id, serviceID: serviceID)
        } catch {
            fail(serviceID: serviceID, runID: runID, failure: .logInitialization(error.localizedDescription))
            throw WorktreeError.invalid(error.localizedDescription)
        }
        guard isCurrentRun(runID, for: serviceID, expected: .preparing) else {
            throw WorktreeError.invalid("Worktree 准备已取消。")
        }

        pendingSetups[serviceID] = PendingServiceSetup(
            workspaceID: workspace.id,
            attemptRunID: runID,
            preparation: preparation,
            workingDirectory: workingDirectory,
            zshPath: zsh.path,
            environment: EnvironmentMerger.merge(
                captured: capturedEnvironment,
                workspace: workspace.environment,
                service: service.environment
            ),
            preferences: preferences,
            force: true,
            launch: nil
        )

        let result = await withCheckedContinuation { continuation in
            manualSetupContinuations[serviceID] = continuation
            Task { [weak self] in
                await self?.beginSetup(serviceID: serviceID, attemptRunID: runID)
            }
        }
        switch result {
        case .success:
            return
        case let .failure(error):
            throw error
        }
    }

    public func stop(serviceID: UUID) async {
        guard let runtime = runtimes[serviceID], let runID = runIDs[serviceID] else { return }
        switch runtime.state {
        case .stopped, .failed, .stopping:
            return
        case .preparing, .starting:
            guard runnerStartedRuns[serviceID] == runID else {
                // No confirmed Runner exists yet. Invalidate this run before publishing
                // stopped so queued Runner events cannot turn the cancellation into a failure.
                cancelHealth(serviceID: serviceID, runID: runID)
                runIDs.removeValue(forKey: serviceID)
                runnerStartedRuns.removeValue(forKey: serviceID)
                healthConfigs.removeValue(forKey: serviceID)
                setRuntime(.init(workspaceID: runtime.workspaceID, serviceID: serviceID, state: .stopped))
                if case .preparing = runtime.state {
                    finishSetup(
                        serviceID: serviceID,
                        attemptRunID: runID,
                        result: .failure(.invalid("Worktree 准备已取消。"))
                    )
                }
                return
            }
            setRuntime(.init(workspaceID: runtime.workspaceID, serviceID: serviceID, state: .stopping(runID: runID)))
        case .running, .ready, .unready:
            setRuntime(.init(workspaceID: runtime.workspaceID, serviceID: serviceID, state: .stopping(runID: runID)))
        }

        cancelHealth(serviceID: serviceID, runID: runID)
        do {
            try await runner.stop(runID: runID)
        } catch {
            let isSetupRun = pendingSetups[serviceID]?.attemptRunID == runID
            fail(
                serviceID: serviceID,
                runID: runID,
                failure: isSetupRun
                    ? .setupFailed(error.localizedDescription)
                    : .runnerLaunch(error.localizedDescription)
            )
            if isSetupRun {
                finishSetup(
                    serviceID: serviceID,
                    attemptRunID: runID,
                    result: .failure(.invalid(error.localizedDescription))
                )
            }
        }
    }

    public func startAll(workspace: WorkspaceConfig, preferences: PreferencesConfig = .default) async {
        for service in workspace.services where service.includeInStartAll && state(for: service.id) == .stopped {
            await start(service: service, workspace: workspace, preferences: preferences)
        }
    }

    /// Refreshes the same per-zsh provider cache consumed by `start`, avoiding a second
    /// application-level cache that could disagree with the supervisor.
    public func refreshShellEnvironment(preferences: PreferencesConfig) async throws -> ZshResolution {
        let zsh = try resolveZsh(preferences: preferences)
        _ = try await provider(for: zsh.path).refresh()
        return zsh
    }

    public func stopAll(workspaceID: UUID) async {
        let serviceIDs = runtimes.values
            .filter { $0.workspaceID == workspaceID }
            .map(\.serviceID)
        for serviceID in serviceIDs {
            await stop(serviceID: serviceID)
        }
    }

    private func consume(
        _ stream: AsyncStream<ServiceRuntimeEvent>,
        workspaceID: UUID,
        serviceID: UUID,
        runID: UUID
    ) {
        Task { [weak self] in
            for await event in stream {
                await self?.handle(event, workspaceID: workspaceID, serviceID: serviceID, runID: runID)
            }
            await self?.streamEnded(workspaceID: workspaceID, serviceID: serviceID, runID: runID)
        }
    }

    private func handle(
        _ event: ServiceRuntimeEvent,
        workspaceID: UUID,
        serviceID: UUID,
        runID: UUID
    ) async {
        guard isCurrentRun(runID, for: serviceID), event.associatedRunID == runID else { return }
        switch event {
        case let .runner(runnerEvent):
            await handle(runnerEvent, serviceID: serviceID, runID: runID)
        case let .stdout(eventRunID, data) where eventRunID == runID:
            await logStore?.append(
                data: data,
                stream: .stdout,
                workspaceID: workspaceID,
                serviceID: serviceID,
                runID: runID
            )
        case let .stderr(eventRunID, data) where eventRunID == runID:
            await logStore?.append(
                data: data,
                stream: .stderr,
                workspaceID: workspaceID,
                serviceID: serviceID,
                runID: runID
            )
        case let .channelFailure(eventRunID, message) where eventRunID == runID:
            let requestedStop = isStopping(serviceID: serviceID, runID: runID)
            if let pending = pendingSetups[serviceID], pending.attemptRunID == runID {
                if requestedStop {
                    setStopped(serviceID: serviceID)
                    finishSetup(
                        serviceID: serviceID,
                        attemptRunID: runID,
                        result: .failure(.invalid("Worktree 准备已取消。"))
                    )
                } else {
                    fail(serviceID: serviceID, runID: runID, failure: .setupFailed(message))
                    finishSetup(
                        serviceID: serviceID,
                        attemptRunID: runID,
                        result: .failure(.invalid(message))
                    )
                }
            } else if requestedStop {
                setStopped(serviceID: serviceID)
            } else {
                fail(serviceID: serviceID, runID: runID, failure: .runnerChannel(message))
            }
        case .stdout, .stderr, .channelFailure:
            break
        }
        // Publish only after side effects such as log persistence complete. App-facing
        // observers can then read any warning emitted by the same event without racing it.
        publish(.init(workspaceID: workspaceID, serviceID: serviceID, event: event))
    }

    private func handle(_ event: RunnerEvent, serviceID: UUID, runID: UUID) async {
        guard event.associatedRunID == runID else { return }
        guard let runtime = runtimes[serviceID] else { return }
        if let pending = pendingSetups[serviceID], pending.attemptRunID == runID {
            await handleSetupEvent(event, serviceID: serviceID, runID: runID)
            return
        }
        switch event {
        case .started:
            if case .starting = runtime.state {
                runnerStartedRuns[serviceID] = runID
                guard healthConfigs[serviceID]?.runID == runID,
                      let healthConfig = healthConfigs[serviceID]?.config
                else { return }
                await startHealth(serviceID: serviceID, runID: runID, config: healthConfig)
            }
        case .stopPhase:
            break
        case .exited:
            if isStopping(serviceID: serviceID, runID: runID) {
                setStopped(serviceID: serviceID)
            } else {
                fail(serviceID: serviceID, runID: runID, failure: .unexpectedExit)
            }
        case let .error(_, message):
            fail(serviceID: serviceID, runID: runID, failure: .runnerLaunch(message))
        }
    }

    private func streamEnded(workspaceID: UUID, serviceID: UUID, runID: UUID) async {
        await logStore?.finishStream(
            stream: .stdout,
            workspaceID: workspaceID,
            serviceID: serviceID,
            runID: runID
        )
        await logStore?.finishStream(
            stream: .stderr,
            workspaceID: workspaceID,
            serviceID: serviceID,
            runID: runID
        )
        guard isCurrentRun(runID, for: serviceID), let runtime = runtimes[serviceID] else { return }
        if let pending = pendingSetups[serviceID], pending.attemptRunID == runID {
            if isStopping(serviceID: serviceID, runID: runID) {
                setStopped(serviceID: serviceID)
                finishSetup(
                    serviceID: serviceID,
                    attemptRunID: runID,
                    result: .failure(.invalid("Worktree 准备已取消。"))
                )
            } else {
                let message = "Runner stream closed before Worktree setup finished."
                fail(serviceID: serviceID, runID: runID, failure: .setupFailed(message))
                finishSetup(
                    serviceID: serviceID,
                    attemptRunID: runID,
                    result: .failure(.invalid(message))
                )
            }
            return
        }
        switch runtime.state {
        case .stopped, .failed:
            return
        case .stopping:
            setStopped(serviceID: serviceID)
        case .preparing, .starting, .running, .ready, .unready:
            fail(serviceID: serviceID, runID: runID, failure: .runnerChannel("Runner stream closed before it reported an exit."))
        }
    }

    private func handleSetupEvent(_ event: RunnerEvent, serviceID: UUID, runID: UUID) async {
        guard let pending = pendingSetups[serviceID], pending.attemptRunID == runID else { return }
        switch event {
        case .started:
            if isCurrentRun(runID, for: serviceID, expected: .preparing) {
                runnerStartedRuns[serviceID] = runID
            }
        case .stopPhase:
            break
        case let .exited(_, code, signal):
            if isStopping(serviceID: serviceID, runID: runID) {
                setStopped(serviceID: serviceID)
                finishSetup(
                    serviceID: serviceID,
                    attemptRunID: runID,
                    result: .failure(.invalid("Worktree 准备已取消。"))
                )
                return
            }
            guard code == 0, signal == nil else {
                let message = Self.setupExitMessage(code: code, signal: signal)
                fail(serviceID: serviceID, runID: runID, failure: .setupFailed(message))
                finishSetup(
                    serviceID: serviceID,
                    attemptRunID: runID,
                    result: .failure(.invalid(message))
                )
                return
            }
            await setupState.markPrepared(
                scopeID: pending.preparation.scopeID,
                fingerprint: pending.preparation.fingerprint,
                workspaceID: pending.preparation.workspaceID,
                worktreePath: pending.preparation.worktreePath
            )
            let stillPreparing = isCurrentRun(runID, for: serviceID, expected: .preparing)
            let stopping = isStopping(serviceID: serviceID, runID: runID)
            finishSetup(serviceID: serviceID, attemptRunID: runID, result: .success(()))
            if stopping {
                setStopped(serviceID: serviceID)
                return
            }
            guard stillPreparing else { return }
            guard let launch = pending.launch else {
                setStopped(serviceID: serviceID)
                return
            }
            await launchService(after: pending, launch: launch)
        case let .error(_, message):
            fail(serviceID: serviceID, runID: runID, failure: .setupFailed(message))
            finishSetup(
                serviceID: serviceID,
                attemptRunID: runID,
                result: .failure(.invalid(message))
            )
        }
    }

    private func beginSetup(serviceID: UUID, attemptRunID: UUID) async {
        guard let initial = pendingSetups[serviceID], initial.attemptRunID == attemptRunID else { return }
        let workingDirectory = initial.workingDirectory
        await acquireSetupLock(directory: workingDirectory, token: attemptRunID)
        guard let pending = pendingSetups[serviceID], pending.attemptRunID == attemptRunID else {
            releaseSetupLock(directory: workingDirectory, token: attemptRunID)
            return
        }
        guard isCurrentRun(attemptRunID, for: serviceID, expected: .preparing) else {
            finishSetup(
                serviceID: serviceID,
                attemptRunID: attemptRunID,
                result: .failure(.invalid("Worktree 准备已取消。"))
            )
            return
        }
        if !pending.force {
            let alreadyPrepared = await setupState.isPrepared(
                scopeID: pending.preparation.scopeID,
                fingerprint: pending.preparation.fingerprint
            )
            if alreadyPrepared {
                let stillPreparing = isCurrentRun(attemptRunID, for: serviceID, expected: .preparing)
                let stopping = isStopping(serviceID: serviceID, runID: attemptRunID)
                finishSetup(serviceID: serviceID, attemptRunID: attemptRunID, result: .success(()))
                if stopping {
                    setStopped(serviceID: serviceID)
                    return
                }
                guard stillPreparing else { return }
                if let launch = pending.launch {
                    await launchService(after: pending, launch: launch)
                } else {
                    setStopped(serviceID: serviceID)
                }
                return
            }
        }
        guard isCurrentRun(attemptRunID, for: serviceID, expected: .preparing) else {
            finishSetup(
                serviceID: serviceID,
                attemptRunID: attemptRunID,
                result: .failure(.invalid("Worktree 准备已取消。"))
            )
            return
        }

        let request = RunnerLaunchRequest(
            runID: attemptRunID,
            zshPath: pending.zshPath,
            command: pending.preparation.command,
            workingDirectory: pending.workingDirectory,
            environment: pending.environment,
            sigintGraceSeconds: pending.preferences.sigintGraceSeconds,
            sigtermGraceSeconds: pending.preferences.sigtermGraceSeconds
        )
        do {
            let stream = try await runner.launch(request)
            guard pendingSetups[serviceID]?.attemptRunID == attemptRunID,
                  isCurrentRun(attemptRunID, for: serviceID, expected: .preparing) else {
                try? await runner.stop(runID: attemptRunID)
                return
            }
            consume(stream, workspaceID: pending.workspaceID, serviceID: serviceID, runID: attemptRunID)
        } catch {
            let message = error.localizedDescription
            fail(serviceID: serviceID, runID: attemptRunID, failure: .setupFailed(message))
            finishSetup(
                serviceID: serviceID,
                attemptRunID: attemptRunID,
                result: .failure(.invalid(message))
            )
        }
    }

    private func launchService(after pending: PendingServiceSetup, launch: ServiceLaunchContext) async {
        let serviceID = launch.service.id
        let serviceRunID = UUID()
        guard isCurrentRun(pending.attemptRunID, for: serviceID, expected: .preparing) else { return }
        runnerStartedRuns.removeValue(forKey: serviceID)
        healthConfigs[serviceID] = (serviceRunID, launch.service.healthCheck)
        runIDs[serviceID] = serviceRunID
        setRuntime(.init(workspaceID: pending.workspaceID, serviceID: serviceID, state: .starting(runID: serviceRunID)))
        let request = RunnerLaunchRequest(
            runID: serviceRunID,
            zshPath: pending.zshPath,
            command: launch.service.command,
            workingDirectory: pending.workingDirectory,
            environment: pending.environment,
            sigintGraceSeconds: pending.preferences.sigintGraceSeconds,
            sigtermGraceSeconds: pending.preferences.sigtermGraceSeconds
        )
        do {
            let stream = try await runner.launch(request)
            guard isCurrentRun(serviceRunID, for: serviceID, expected: .starting) else {
                try? await runner.stop(runID: serviceRunID)
                return
            }
            consume(stream, workspaceID: pending.workspaceID, serviceID: serviceID, runID: serviceRunID)
        } catch {
            fail(serviceID: serviceID, runID: serviceRunID, failure: .runnerLaunch(error.localizedDescription))
        }
    }

    private func finishSetup(serviceID: UUID, attemptRunID: UUID, result: Result<Void, WorktreeError>) {
        guard let pending = pendingSetups[serviceID], pending.attemptRunID == attemptRunID else { return }
        pendingSetups.removeValue(forKey: serviceID)
        releaseSetupLock(directory: pending.workingDirectory, token: attemptRunID)
        if let continuation = manualSetupContinuations.removeValue(forKey: serviceID) {
            continuation.resume(returning: result)
        }
    }

    private func acquireSetupLock(directory: String, token: UUID) async {
        if setupLocks[directory] == nil {
            setupLocks[directory] = token
            return
        }
        await withCheckedContinuation { continuation in
            setupWaiters[directory, default: []].append((token: token, continuation: continuation))
        }
    }

    private func releaseSetupLock(directory: String, token: UUID) {
        guard setupLocks[directory] == token else { return }
        if var waiters = setupWaiters[directory], !waiters.isEmpty {
            let next = waiters.removeFirst()
            setupWaiters[directory] = waiters.isEmpty ? nil : waiters
            setupLocks[directory] = next.token
            next.continuation.resume()
        } else {
            setupLocks[directory] = nil
        }
    }

    private static func setupExitMessage(code: Int32?, signal: Int32?) -> String {
        if let code {
            return "Worktree 准备命令失败（退出码 \(code)）。"
        }
        if let signal {
            return "Worktree 准备命令被信号 \(signal) 终止。"
        }
        return "Worktree 准备命令异常结束。"
    }

    private func startHealth(serviceID: UUID, runID: UUID, config: HealthCheckConfig) async {
        noneHealthTasks.removeValue(forKey: serviceID)?.cancel()
        await healthChecker.cancel(serviceID: serviceID)
        switch config {
        case .none:
            let delay = noneRunningDelay
            noneHealthTasks[serviceID] = Task { [weak self] in
                do {
                    try await Task.sleep(for: delay)
                } catch {
                    return
                }
                await self?.markNoneHealthRunning(serviceID: serviceID, runID: runID)
            }
        case .http, .tcp:
            let stream = await healthChecker.start(serviceID: serviceID, runID: runID, config: config)
            Task { [weak self] in
                for await result in stream {
                    await self?.handleHealth(result, serviceID: serviceID, runID: runID)
                }
            }
        }
    }

    private func markNoneHealthRunning(serviceID: UUID, runID: UUID) {
        guard isCurrentRun(runID, for: serviceID), runnerStartedRuns[serviceID] == runID,
              let runtime = runtimes[serviceID], case .starting = runtime.state
        else { return }
        noneHealthTasks.removeValue(forKey: serviceID)
        setRuntime(.init(workspaceID: runtime.workspaceID, serviceID: serviceID, state: .running(runID: runID)))
    }

    private func handleHealth(_ result: HealthProbeResult, serviceID: UUID, runID: UUID) {
        guard isCurrentRun(runID, for: serviceID), runnerStartedRuns[serviceID] == runID,
              let runtime = runtimes[serviceID]
        else { return }
        switch runtime.state {
        case .stopping, .stopped, .failed:
            return
        case .preparing, .starting, .running, .ready, .unready:
            let state: ServiceState
            switch result {
            case .ready:
                state = .ready(runID: runID)
            case let .unready(reason):
                state = .unready(runID: runID, reason: reason)
            }
            setRuntime(.init(workspaceID: runtime.workspaceID, serviceID: serviceID, state: state))
        }
    }

    private func cancelHealth(serviceID: UUID, runID: UUID? = nil) {
        noneHealthTasks.removeValue(forKey: serviceID)?.cancel()
        Task { [healthChecker] in
            await healthChecker.cancel(serviceID: serviceID, runID: runID)
        }
    }

    private func provider(for zshPath: String) -> any ShellEnvironmentProviding {
        if let provider = providersByZshPath[zshPath] { return provider }
        let provider = environmentProviderFactory.makeProvider(zshPath: zshPath)
        providersByZshPath[zshPath] = provider
        return provider
    }

    private func resolveZsh(preferences: PreferencesConfig) throws -> ZshResolution {
        var environment = ProcessInfo.processInfo.environment
        let preferredPath = preferences.shellPath.trimmingCharacters(in: .whitespacesAndNewlines)
        if !preferredPath.isEmpty {
            environment["SHELL"] = preferredPath
        }
        return try zshResolver.resolve(environment: environment)
    }

    private enum ExpectedState {
        case preparing
        case starting
    }

    private func isCurrentRun(_ runID: UUID, for serviceID: UUID, expected: ExpectedState? = nil) -> Bool {
        guard runIDs[serviceID] == runID, let state = runtimes[serviceID]?.state else { return false }
        guard let expected else { return true }
        if case (.starting, .starting) = (expected, state) { return true }
        if case (.preparing, .preparing) = (expected, state) { return true }
        return false
    }

    private func isStopping(serviceID: UUID, runID: UUID) -> Bool {
        guard runIDs[serviceID] == runID, case .stopping = runtimes[serviceID]?.state else { return false }
        return true
    }

    private func fail(serviceID: UUID, runID: UUID, failure: ServiceFailure) {
        guard isCurrentRun(runID, for: serviceID), let runtime = runtimes[serviceID] else { return }
        cancelHealth(serviceID: serviceID, runID: runID)
        runnerStartedRuns.removeValue(forKey: serviceID)
        healthConfigs.removeValue(forKey: serviceID)
        setRuntime(.init(workspaceID: runtime.workspaceID, serviceID: serviceID, state: .failed(failure)))
    }

    private func setStopped(serviceID: UUID) {
        guard let runtime = runtimes[serviceID] else { return }
        cancelHealth(serviceID: serviceID, runID: runIDs[serviceID])
        runnerStartedRuns.removeValue(forKey: serviceID)
        healthConfigs.removeValue(forKey: serviceID)
        setRuntime(.init(workspaceID: runtime.workspaceID, serviceID: serviceID, state: .stopped))
    }

    private func setRuntime(_ runtime: ServiceRuntime) {
        var runtime = runtime
        runtime.startedAt = startTimes[runtime.serviceID]
        runtimes[runtime.serviceID] = runtime
        for continuation in stateContinuations.values {
            continuation.yield(runtime)
        }
    }

    private func publish(_ event: SupervisedServiceRuntimeEvent) {
        for continuation in eventContinuations.values {
            continuation.yield(event)
        }
    }

    private func removeStateContinuation(_ id: UUID) {
        stateContinuations.removeValue(forKey: id)
    }

    private func removeEventContinuation(_ id: UUID) {
        eventContinuations.removeValue(forKey: id)
    }

    private func resolveWorkingDirectory(service: ServiceConfig, workspace: WorkspaceConfig) throws -> String {
        let root = URL(fileURLWithPath: workspace.rootDirectory, isDirectory: true).standardizedFileURL
        guard workspace.rootDirectory.hasPrefix("/"), root.path == workspace.rootDirectory, isDirectory(root) else {
            throw WorkingDirectoryResolutionError.invalidWorkspaceRoot(workspace.rootDirectory)
        }
        switch service.workingDirectory {
        case let .relative(path):
            guard !path.isEmpty, !URL(fileURLWithPath: path).pathComponents.contains("..") else {
                throw WorkingDirectoryResolutionError.invalidRelativePath(path)
            }
            let resolved = root.appendingPathComponent(path, isDirectory: true).standardizedFileURL
            guard resolved.path == root.path || resolved.path.hasPrefix(root.path + "/"), isDirectory(resolved) else {
                throw WorkingDirectoryResolutionError.missingDirectory(resolved.path)
            }
            return resolved.path
        case let .absolute(path):
            let resolved = URL(fileURLWithPath: path, isDirectory: true).standardizedFileURL
            guard path.hasPrefix("/"), resolved.path == path, isDirectory(resolved) else {
                throw WorkingDirectoryResolutionError.missingDirectory(path)
            }
            return resolved.path
        }
    }

    private func isDirectory(_ url: URL) -> Bool {
        var isDirectory: ObjCBool = false
        return fileManager.fileExists(atPath: url.path, isDirectory: &isDirectory) && isDirectory.boolValue
    }
}

public enum WorkingDirectoryResolutionError: Error, Equatable, Sendable, LocalizedError {
    case invalidWorkspaceRoot(String)
    case invalidRelativePath(String)
    case missingDirectory(String)

    public var errorDescription: String? {
        switch self {
        case let .invalidWorkspaceRoot(path):
            "Workspace root is not an existing standardized absolute directory: \(path)."
        case let .invalidRelativePath(path):
            "Service working directory must be a non-empty relative path without '..': \(path)."
        case let .missingDirectory(path):
            "Service working directory does not exist: \(path)."
        }
    }
}

private extension RunnerEvent {
    var associatedRunID: UUID {
        switch self {
        case let .started(runID, _, _), let .stopPhase(runID, _), let .exited(runID, _, _), let .error(runID, _):
            runID
        }
    }
}

private extension ServiceRuntimeEvent {
    var associatedRunID: UUID {
        switch self {
        case let .runner(event):
            event.associatedRunID
        case let .stdout(runID, _), let .stderr(runID, _), let .channelFailure(runID, _):
            runID
        }
    }
}
