import Foundation
import XCTest
@testable import DevBarCore

@MainActor
final class AppStateTests: XCTestCase {
    func testFirstLaunchLoadsEmptyConfigurationAndStartsShellWarmup() async throws {
        let configuration = FakeConfigurationStore(result: .success(.empty))
        let shell = FakeShellEnvironment(result: .success(["PATH": "/usr/bin"]))
        let appState = makeAppState(configuration: configuration, shell: shell)

        appState.start()
        try await waitUntil { appState.isConfigurationReady && appState.isShellEnvironmentReady }

        XCTAssertTrue(appState.isFirstLaunch)
        XCTAssertEqual(appState.aggregateStatus, .neutral)
        let shellCallCount = await shell.callCount()
        XCTAssertEqual(shellCallCount, 1)
    }

    func testConfigurationFailureAndLogWarningBothMakeAggregateStatusError() async throws {
        let configuration = FakeConfigurationStore(result: .failure(FakeError.configuration))
        let warning = LogStoreWarning(serviceID: UUID(), kind: .write, message: "Disk unavailable")
        let logs = FakeLogs(warnings: [warning])
        let appState = makeAppState(configuration: configuration, logs: logs)

        appState.start()
        try await waitUntil { appState.alert?.kind == .configurationRecovery && !appState.logWarnings.isEmpty }

        XCTAssertEqual(appState.aggregateStatus, .error)
        XCTAssertFalse(appState.isConfigurationReady)
        XCTAssertEqual(appState.alert?.kind, .configurationRecovery)
    }

    func testStartAndStopDelegateToConfiguredWorkspaceOnlyAfterShellIsReady() async throws {
        let workspace = workspace()
        let supervisor = FakeSupervisor()
        let appState = makeAppState(configuration: .init(result: .success(config(workspaces: [workspace]))), supervisor: supervisor)

        appState.start()
        try await waitUntil { appState.isConfigurationReady && appState.isShellEnvironmentReady }
        await appState.startAll(workspaceID: workspace.id)
        await appState.stopAll(workspaceID: workspace.id)

        let startedWorkspaces = await supervisor.startedWorkspaceIDs()
        let stoppedWorkspaces = await supervisor.stoppedWorkspaceIDs()
        XCTAssertEqual(startedWorkspaces, [workspace.id])
        XCTAssertEqual(stoppedWorkspaces, [workspace.id])
    }

    func testGlobalStartAndStopDelegateToEveryConfiguredWorkspace() async throws {
        let first = workspace()
        let second = WorkspaceConfig(
            name: "Second Workspace",
            rootDirectory: first.rootDirectory,
            iconSymbol: first.iconSymbol,
            tintHex: first.tintHex,
            environment: first.environment,
            services: workspace().services
        )
        let supervisor = FakeSupervisor()
        let appState = makeAppState(
            configuration: .init(result: .success(config(workspaces: [first, second]))),
            supervisor: supervisor
        )

        appState.start()
        try await waitUntil { appState.isConfigurationReady && appState.isShellEnvironmentReady }
        await appState.startAll()
        await appState.stopAll()

        let startedWorkspaces = await supervisor.startedWorkspaceIDs()
        let stoppedWorkspaces = await supervisor.stoppedWorkspaceIDs()
        XCTAssertEqual(startedWorkspaces, [first.id, second.id])
        XCTAssertEqual(stoppedWorkspaces, [first.id, second.id])
    }

    func testStopCancelsDefaultStartWaitingForPortResolution() async throws {
        let workspace = workspace()
        let gate = ConfigurationEventGate()
        let supervisor = FakeSupervisor()
        let appState = AppState(
            configurationStore: FakeConfigurationStore(result: .success(config(workspaces: [workspace]))),
            supervisor: supervisor, shellEnvironment: FakeShellEnvironment(result: .success([:])),
            logs: FakeLogs(warnings: []), resolveHealthPort: { _ in await gate.wait(); return 3000 }
        )
        try await waitUntil { appState.isConfigurationReady && appState.isShellEnvironmentReady }
        let serviceID = workspace.services[0].id
        let start = Task { await appState.start(serviceID: serviceID, workspaceID: workspace.id) }
        await gate.waitUntilEntered()
        await appState.stop(serviceID: serviceID)
        await gate.release()
        _ = await start.value
        let launched = await supervisor.startedServiceIDs()
        XCTAssertTrue(launched.isEmpty)
    }

    func testBulkStartOnlyLaunchesServicesSelectedBeforePortResolution() async throws {
        var workspace = workspace()
        let initiallyRunning = ServiceConfig(name: "API", workingDirectory: .relative("."), command: "echo api")
        workspace.services.append(initiallyRunning)
        let workspaceID = workspace.id
        let eligibleID = workspace.services[0].id
        let gate = ConfigurationEventGate()
        let supervisor = FakeSupervisor()
        let appState = AppState(
            configurationStore: FakeConfigurationStore(result: .success(config(workspaces: [workspace]))),
            supervisor: supervisor, shellEnvironment: FakeShellEnvironment(result: .success([:])),
            logs: FakeLogs(warnings: []), resolveHealthPort: { _ in await gate.wait(); return 3000 }
        )
        try await waitUntil { appState.isConfigurationReady && appState.isShellEnvironmentReady }
        await supervisor.emit(.init(workspaceID: workspaceID, serviceID: initiallyRunning.id, state: .running(runID: UUID())))
        try await waitUntil { appState.hasActiveServices }
        let start = Task { await appState.startAll(workspaceID: workspaceID) }
        await gate.waitUntilEntered()
        await supervisor.emit(.init(workspaceID: workspaceID, serviceID: initiallyRunning.id, state: .stopped))
        try await waitUntil { !appState.hasActiveServices }
        await gate.release()
        _ = await start.value
        let launched = await supervisor.startedServiceIDs()
        XCTAssertEqual(launched, [eligibleID])
    }

    func testWorktreeStartInheritsServiceConfigurationWithoutRule() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let main = root.appendingPathComponent("main")
        let branch = root.appendingPathComponent("branch")
        try FileManager.default.createDirectory(at: main, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        try git(["init", "--initial-branch=main"], at: main)
        try git(["commit", "--allow-empty", "-m", "fixture"], at: main)
        try git(["worktree", "add", "-b", "feature", branch.path], at: main)

        let port = try XCTUnwrap((51_100..<52_100).first(where: { WorktreeTarget.portIsFree($0) }))
        let service = ServiceConfig(
            name: "Web",
            workingDirectory: .relative("."),
            command: "echo inherited",
            environment: [.init(key: "MODE", value: "worktree")],
            healthCheck: .tcp(host: "127.0.0.1", port: port),
            listeningPorts: [port]
        )
        let workspace = WorkspaceConfig(
            name: "Workspace",
            rootDirectory: main.path,
            iconSymbol: "terminal.fill",
            tintHex: "#FF7A59",
            environment: [.init(key: "WORKSPACE_VALUE", value: "yes")],
            services: [service]
        )
        let supervisor = FakeSupervisor()
        let appState = makeAppState(
            configuration: .init(result: .success(config(workspaces: [workspace]))),
            supervisor: supervisor
        )
        appState.start()
        try await waitUntil { appState.isConfigurationReady && appState.isShellEnvironmentReady }

        try await appState.startWorktree(
            workspaceID: workspace.id,
            path: WorktreeTarget.canonical(branch.path),
            serviceID: service.id
        )

        let launches = await supervisor.startedConfigurations()
        XCTAssertEqual(launches.count, 1)
        XCTAssertEqual(launches[0].command, service.command)
        XCTAssertEqual(launches[0].environment, service.environment)
        XCTAssertEqual(launches[0].workingDirectory, .relative("."))
        XCTAssertEqual(launches[0].healthCheck, service.healthCheck)
        XCTAssertEqual(launches[0].listeningPorts, service.listeningPorts)
    }

    func testMutualExclusionGroupAutomaticallyStopsRunningMember() async throws {
        var workspace = workspace()
        let first = ServiceConfig(
            name: "First",
            workingDirectory: .relative("."),
            command: "echo first",
            mutualExclusionGroup: "shared"
        )
        let second = ServiceConfig(
            name: "Second",
            workingDirectory: .relative("."),
            command: "echo second",
            mutualExclusionGroup: "shared"
        )
        workspace.services = [first, second]
        let supervisor = FakeSupervisor()
        let appState = makeAppState(
            configuration: .init(result: .success(config(workspaces: [workspace]))),
            supervisor: supervisor
        )
        appState.start()
        try await waitUntil { appState.isConfigurationReady && appState.isShellEnvironmentReady }

        let firstError = await appState.start(serviceID: first.id, workspaceID: workspace.id)
        try await waitUntil { appState.hasActiveServices }
        let secondError = await appState.start(serviceID: second.id, workspaceID: workspace.id)

        XCTAssertNil(firstError)
        XCTAssertNil(secondError)
        let stoppedServiceIDs = await supervisor.stoppedServiceIDs()
        let startedServiceIDs = await supervisor.startedServiceIDs()
        XCTAssertEqual(stoppedServiceIDs, [first.id])
        XCTAssertEqual(startedServiceIDs, [first.id, second.id])
    }

    func testMutualExclusionRejectsTwoGroupMembersInOneBatch() async throws {
        var workspace = workspace()
        workspace.services = [
            ServiceConfig(
                name: "First",
                workingDirectory: .relative("."),
                command: "echo first",
                mutualExclusionGroup: "shared"
            ),
            ServiceConfig(
                name: "Second",
                workingDirectory: .relative("."),
                command: "echo second",
                mutualExclusionGroup: "shared"
            )
        ]
        let supervisor = FakeSupervisor()
        let appState = makeAppState(
            configuration: .init(result: .success(config(workspaces: [workspace]))),
            supervisor: supervisor
        )
        appState.start()
        try await waitUntil { appState.isConfigurationReady && appState.isShellEnvironmentReady }

        let error = await appState.startAll(workspaceID: workspace.id)

        XCTAssertTrue(error?.localizedDescription.contains("互斥组") == true)
        let startedServiceIDs = await supervisor.startedServiceIDs()
        XCTAssertTrue(startedServiceIDs.isEmpty)
    }

    func testOneTimePortUpdatesLaunchEnvironmentAndHealthWithoutPersisting() async throws {
        let port = try XCTUnwrap((50_000..<51_000).first(where: { WorktreeTarget.portIsFree($0) }))
        let service = ServiceConfig(
            name: "Web",
            workingDirectory: .relative("."),
            command: "echo web",
            healthCheck: .tcp(host: "127.0.0.1", port: 3000),
            portEnvironmentVariable: "APP_PORT"
        )
        let workspace = WorkspaceConfig(
            name: "Workspace",
            rootDirectory: "/tmp",
            iconSymbol: "terminal.fill",
            tintHex: "#FF7A59",
            environment: [],
            services: [service]
        )
        let store = FakeConfigurationStore(result: .success(config(workspaces: [workspace])))
        let supervisor = FakeSupervisor()
        let appState = makeAppState(configuration: store, supervisor: supervisor)
        appState.start()
        try await waitUntil { appState.isConfigurationReady && appState.isShellEnvironmentReady }

        let error = await appState.start(serviceID: service.id, workspaceID: workspace.id, port: port)

        XCTAssertNil(error)
        let configurations = await supervisor.startedConfigurations()
        let launch = try XCTUnwrap(configurations.first)
        XCTAssertEqual(launch.environment, [.init(key: "APP_PORT", value: String(port))])
        XCTAssertEqual(launch.healthCheck, .tcp(host: "127.0.0.1", port: port))
        XCTAssertEqual(launch.listeningPorts, [port])
        let savedConfigurations = await store.savedConfigurations()
        XCTAssertTrue(savedConfigurations.isEmpty)
        XCTAssertEqual(appState.config.workspaces[0].services[0], service)
    }

    func testOneTimePortKeepsRemoteTCPHealthCheckUnchanged() async throws {
        let port = try XCTUnwrap((53_300..<54_300).first(where: { WorktreeTarget.portIsFree($0) }))
        let remoteHealth = HealthCheckConfig.tcp(host: "remote-service.invalid", port: 3000)
        let service = ServiceConfig(
            name: "Web",
            workingDirectory: .relative("."),
            command: "echo web",
            healthCheck: remoteHealth,
            portEnvironmentVariable: "APP_PORT"
        )
        let workspace = WorkspaceConfig(
            name: "Workspace",
            rootDirectory: "/tmp",
            iconSymbol: "terminal.fill",
            tintHex: "#FF7A59",
            environment: [],
            services: [service]
        )
        let supervisor = FakeSupervisor()
        let appState = makeAppState(
            configuration: .init(result: .success(config(workspaces: [workspace]))),
            supervisor: supervisor
        )
        appState.start()
        try await waitUntil { appState.isConfigurationReady && appState.isShellEnvironmentReady }

        let error = await appState.start(serviceID: service.id, workspaceID: workspace.id, port: port)

        XCTAssertNil(error)
        let configurations = await supervisor.startedConfigurations()
        let launch = try XCTUnwrap(configurations.first)
        XCTAssertEqual(launch.healthCheck, remoteHealth)
        XCTAssertEqual(launch.listeningPorts, [port])
        XCTAssertEqual(launch.environment, [.init(key: "APP_PORT", value: String(port))])
    }

    func testOneTimePortOverridesWorktreeConfigurationWithoutPersisting() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let main = root.appendingPathComponent("main")
        let branch = root.appendingPathComponent("branch")
        try FileManager.default.createDirectory(at: main, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        try git(["init", "--initial-branch=main"], at: main)
        try git(["commit", "--allow-empty", "-m", "fixture"], at: main)
        try git(["worktree", "add", "-b", "feature", branch.path], at: main)

        let ports = (52_100..<53_200).filter { WorktreeTarget.portIsFree($0) }
        XCTAssertGreaterThanOrEqual(ports.count, 2)
        let inheritedPort = try XCTUnwrap(ports.first)
        let launchPort = try XCTUnwrap(ports.dropFirst().first)
        let service = ServiceConfig(
            name: "Web",
            workingDirectory: .relative("."),
            command: "echo inherited",
            environment: [.init(key: "APP_PORT", value: String(inheritedPort))],
            healthCheck: .tcp(host: "127.0.0.1", port: inheritedPort),
            listeningPorts: [inheritedPort],
            portEnvironmentVariable: "APP_PORT"
        )
        let workspace = WorkspaceConfig(
            name: "Workspace",
            rootDirectory: main.path,
            iconSymbol: "terminal.fill",
            tintHex: "#FF7A59",
            environment: [],
            services: [service]
        )
        let store = FakeConfigurationStore(result: .success(config(workspaces: [workspace])))
        let supervisor = FakeSupervisor()
        let appState = makeAppState(configuration: store, supervisor: supervisor)
        appState.start()
        try await waitUntil { appState.isConfigurationReady && appState.isShellEnvironmentReady }

        try await appState.startWorktree(
            workspaceID: workspace.id,
            path: WorktreeTarget.canonical(branch.path),
            serviceID: service.id,
            port: launchPort
        )

        let configurations = await supervisor.startedConfigurations()
        let launch = try XCTUnwrap(configurations.first)
        XCTAssertEqual(launch.healthCheck, .tcp(host: "127.0.0.1", port: launchPort))
        XCTAssertEqual(launch.listeningPorts, [launchPort])
        XCTAssertEqual(launch.environment.last(where: { $0.key == "APP_PORT" })?.value, String(launchPort))
        let savedConfigurations = await store.savedConfigurations()
        XCTAssertTrue(savedConfigurations.isEmpty)
        XCTAssertEqual(appState.config.workspaces[0].services[0], service)
    }

    func testMutualExclusionStopFailureDoesNotStartNextMember() async throws {
        let first = ServiceConfig(
            name: "First",
            workingDirectory: .relative("."),
            command: "echo first",
            mutualExclusionGroup: "shared"
        )
        let second = ServiceConfig(
            name: "Second",
            workingDirectory: .relative("."),
            command: "echo second",
            mutualExclusionGroup: "shared"
        )
        let workspace = WorkspaceConfig(
            name: "Workspace",
            rootDirectory: "/tmp",
            iconSymbol: "terminal.fill",
            tintHex: "#FF7A59",
            environment: [],
            services: [first, second]
        )
        let supervisor = FakeSupervisor(failingStopIDs: [first.id])
        let appState = makeAppState(
            configuration: .init(result: .success(config(workspaces: [workspace]))),
            supervisor: supervisor
        )
        appState.start()
        try await waitUntil { appState.isConfigurationReady && appState.isShellEnvironmentReady }

        let firstError = await appState.start(serviceID: first.id, workspaceID: workspace.id)
        XCTAssertNil(firstError)
        try await waitUntil { appState.hasActiveServices }
        let secondError = await appState.start(serviceID: second.id, workspaceID: workspace.id)

        XCTAssertTrue(secondError?.localizedDescription.contains("停止失败") == true)
        let startedServiceIDs = await supervisor.startedServiceIDs()
        XCTAssertEqual(startedServiceIDs, [first.id])
    }

    func testMutualExclusionGroupsDoNotCrossWorkspaceBoundaries() async throws {
        let firstService = ServiceConfig(
            name: "First",
            workingDirectory: .relative("."),
            command: "echo first",
            mutualExclusionGroup: "shared"
        )
        let secondService = ServiceConfig(
            name: "Second",
            workingDirectory: .relative("."),
            command: "echo second",
            mutualExclusionGroup: "shared"
        )
        let firstWorkspace = WorkspaceConfig(
            name: "First Workspace",
            rootDirectory: "/tmp",
            iconSymbol: "terminal.fill",
            tintHex: "#FF7A59",
            environment: [],
            services: [firstService]
        )
        let secondWorkspace = WorkspaceConfig(
            name: "Second Workspace",
            rootDirectory: "/tmp",
            iconSymbol: "terminal.fill",
            tintHex: "#FF7A59",
            environment: [],
            services: [secondService]
        )
        let supervisor = FakeSupervisor()
        let appState = makeAppState(
            configuration: .init(result: .success(config(workspaces: [firstWorkspace, secondWorkspace]))),
            supervisor: supervisor
        )
        appState.start()
        try await waitUntil { appState.isConfigurationReady && appState.isShellEnvironmentReady }

        let firstError = await appState.start(serviceID: firstService.id, workspaceID: firstWorkspace.id)
        XCTAssertNil(firstError)
        try await waitUntil { appState.hasActiveServices }
        let secondError = await appState.start(serviceID: secondService.id, workspaceID: secondWorkspace.id)

        XCTAssertNil(secondError)
        let stoppedServiceIDs = await supervisor.stoppedServiceIDs()
        let startedServiceIDs = await supervisor.startedServiceIDs()
        XCTAssertTrue(stoppedServiceIDs.isEmpty)
        XCTAssertEqual(startedServiceIDs, [firstService.id, secondService.id])
    }

    func testRemovedWorktreeStopsServiceRemovesOverrideAndTrashesLogs() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let main = root.appendingPathComponent("main")
        let branch = root.appendingPathComponent("branch")
        try FileManager.default.createDirectory(at: main, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        try git(["init", "--initial-branch=main"], at: main)
        try git(["commit", "--allow-empty", "-m", "fixture"], at: main)
        try git(["worktree", "add", "-b", "feature", branch.path], at: main)

        let service = ServiceConfig(
            name: "Web",
            workingDirectory: .relative("."),
            command: "echo web",
            listeningPorts: []
        )
        let branchPath = WorktreeTarget.canonical(branch.path)
        var workspace = WorkspaceConfig(
            name: "Workspace",
            rootDirectory: main.path,
            iconSymbol: "terminal.fill",
            tintHex: "#FF7A59",
            environment: [],
            services: [service]
        )
        workspace.worktreeOverrides = [
            branchPath: [
                service.id.uuidString: WorktreeServiceOverride(
                    ports: [],
                    command: nil,
                    relativeDirectory: nil,
                    environment: [],
                    healthCheck: .none
                )
            ]
        ]
        let store = FakeConfigurationStore(result: .success(config(workspaces: [workspace])))
        let logs = FakeLogs(warnings: [])
        let supervisor = FakeSupervisor()
        let trasher = FakeWorktreeLogTrasher()
        let setupState = FakeWorktreeSetupState()
        let appState = AppState(
            configurationStore: store,
            supervisor: supervisor,
            shellEnvironment: FakeShellEnvironment(result: .success([:])),
            logs: logs,
            worktreeSetupState: setupState,
            worktreeLogTrasher: trasher,
            startsImmediately: false
        )
        appState.start()
        try await waitUntil { appState.isConfigurationReady && appState.isShellEnvironmentReady }

        try await appState.startWorktree(
            workspaceID: workspace.id,
            path: branchPath,
            serviceID: service.id
        )
        let instanceID = WorktreeTarget.instanceID(
            workspaceID: workspace.id,
            serviceID: service.id,
            path: branchPath
        )
        try await waitUntil { appState.worktreeInstancePaths[instanceID] == branchPath }
        try git(["worktree", "remove", branch.path], at: main)

        await appState.reconcileRemovedWorktrees()

        let stoppedServiceIDs = await supervisor.stoppedServiceIDs()
        XCTAssertEqual(stoppedServiceIDs, [instanceID])
        XCTAssertNil(appState.config.workspaces[0].worktreeOverrides)
        XCTAssertNil(appState.worktreeInstancePaths[instanceID])
        XCTAssertNil(appState.worktreeLogPaths[instanceID])
        XCTAssertNil(appState.serviceStates[instanceID])
        let savedConfigurations = await store.savedConfigurations()
        XCTAssertEqual(savedConfigurations.count, 1)
        XCTAssertNil(savedConfigurations[0].workspaces[0].worktreeOverrides)
        let trashCalls = await trasher.calls()
        XCTAssertEqual(trashCalls, [
            .init(workspaceID: workspace.id, serviceIDs: [service.id], path: branchPath)
        ])
        let clearedPreparations = await setupState.clearedCalls()
        XCTAssertEqual(clearedPreparations, [
            .init(workspaceID: workspace.id, worktreePath: branchPath)
        ])
    }

    func testWorktreeStartPassesSetupPreparationAndDefaultStartDoesNot() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let main = root.appendingPathComponent("main")
        let branch = root.appendingPathComponent("branch")
        try FileManager.default.createDirectory(at: main, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        try git(["init", "--initial-branch=main"], at: main)
        try git(["commit", "--allow-empty", "-m", "fixture"], at: main)
        try git(["worktree", "add", "-b", "feature", branch.path], at: main)
        let mainWeb = main.appendingPathComponent("web")
        let branchWeb = branch.appendingPathComponent("web")
        try FileManager.default.createDirectory(at: mainWeb, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: branchWeb, withIntermediateDirectories: true)

        let port = try XCTUnwrap((52_100..<53_100).first(where: { WorktreeTarget.portIsFree($0) }))
        let service = ServiceConfig(
            name: "Web",
            workingDirectory: .relative("web"),
            command: "echo web",
            healthCheck: .tcp(host: "127.0.0.1", port: port),
            listeningPorts: [port]
        )
        let branchPath = WorktreeTarget.canonical(branch.path)
        var workspace = WorkspaceConfig(
            name: "Workspace",
            rootDirectory: main.path,
            iconSymbol: "terminal.fill",
            tintHex: "#FF7A59",
            environment: [],
            services: [service]
        )
        workspace.worktreeRules = [
            service.id.uuidString: WorktreeServiceOverride(
                ports: [port],
                command: nil,
                relativeDirectory: nil,
                environment: [],
                healthCheck: service.healthCheck,
                setupCommand: "npm ci"
            )
        ]
        let supervisor = FakeSupervisor()
        let appState = makeAppState(
            configuration: .init(result: .success(config(workspaces: [workspace]))),
            supervisor: supervisor
        )
        appState.start()
        try await waitUntil { appState.isConfigurationReady && appState.isShellEnvironmentReady }

        try await appState.startWorktree(
            workspaceID: workspace.id,
            path: branchPath,
            serviceID: service.id
        )
        let preparations = await supervisor.startedPreparations()
        let preparation = try XCTUnwrap(preparations.first ?? nil)
        let expected = WorktreePreparation(
            workspaceID: workspace.id,
            worktreePath: branchPath,
            workingDirectory: branchWeb.path,
            command: "npm ci"
        )
        XCTAssertEqual(preparation, expected)
        let launches = await supervisor.startedConfigurations()
        XCTAssertEqual(launches.first?.workingDirectory, .relative("web"))

        let instanceID = AppState.instanceID(service.id, workspace: workspace, path: branchPath)
        await appState.stop(serviceID: instanceID)
        try await waitUntil { appState.serviceStates[instanceID] == .stopped }
        let startError = await appState.start(serviceID: service.id, workspaceID: workspace.id)
        XCTAssertNil(startError)
        let allPreparations = await supervisor.startedPreparations()
        XCTAssertEqual(allPreparations.count, 2)
        XCTAssertNil(allPreparations.last ?? nil)
    }

    func testManualPrepareWorktreeUsesResolvedDirectoryAndCommand() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let main = root.appendingPathComponent("main")
        let branch = root.appendingPathComponent("branch")
        try FileManager.default.createDirectory(at: main, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        try git(["init", "--initial-branch=main"], at: main)
        try git(["commit", "--allow-empty", "-m", "fixture"], at: main)
        try git(["worktree", "add", "-b", "feature", branch.path], at: main)
        let branchWeb = branch.appendingPathComponent("web")
        try FileManager.default.createDirectory(at: branchWeb, withIntermediateDirectories: true)

        let service = ServiceConfig(
            name: "Web",
            workingDirectory: .relative("web"),
            command: "echo web",
            listeningPorts: []
        )
        let branchPath = WorktreeTarget.canonical(branch.path)
        var workspace = WorkspaceConfig(
            name: "Workspace",
            rootDirectory: main.path,
            iconSymbol: "terminal.fill",
            tintHex: "#FF7A59",
            environment: [],
            services: [service]
        )
        workspace.worktreeRules = [
            service.id.uuidString: WorktreeServiceOverride(
                ports: [],
                command: nil,
                relativeDirectory: nil,
                environment: [],
                healthCheck: .none,
                setupCommand: "npm ci"
            )
        ]
        let supervisor = FakeSupervisor()
        let appState = makeAppState(
            configuration: .init(result: .success(config(workspaces: [workspace]))),
            supervisor: supervisor
        )
        appState.start()
        try await waitUntil { appState.isConfigurationReady && appState.isShellEnvironmentReady }

        try await appState.prepareWorktree(
            workspaceID: workspace.id,
            path: branchPath,
            serviceID: service.id
        )
        let calls = await supervisor.preparationInvocations()
        let call = try XCTUnwrap(calls.first)
        let instanceID = AppState.instanceID(service.id, workspace: workspace, path: branchPath)
        XCTAssertEqual(calls.count, 1)
        XCTAssertEqual(call.workspaceID, workspace.id)
        XCTAssertEqual(call.service.id, instanceID)
        XCTAssertEqual(call.service.workingDirectory, .relative("web"))
        XCTAssertEqual(call.workingDirectory, branchWeb.path)
        XCTAssertEqual(call.preparation, WorktreePreparation(
            workspaceID: workspace.id,
            worktreePath: branchPath,
            workingDirectory: branchWeb.path,
            command: "npm ci"
        ))
        XCTAssertEqual(appState.worktreeInstancePaths[instanceID], branchPath)

        do {
            try await appState.prepareWorktree(
                workspaceID: workspace.id,
                path: WorktreeTarget.canonical(main.path),
                serviceID: service.id
            )
            XCTFail("Expected main workspace preparation to be rejected")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("仅 Worktree"))
        }
    }

    func testRemovedWorktreeStopFailureKeepsConfigurationAndLogs() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let main = root.appendingPathComponent("main")
        let branch = root.appendingPathComponent("branch")
        try FileManager.default.createDirectory(at: main, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        try git(["init", "--initial-branch=main"], at: main)
        try git(["commit", "--allow-empty", "-m", "fixture"], at: main)
        try git(["worktree", "add", "-b", "feature", branch.path], at: main)

        let service = ServiceConfig(
            name: "Web",
            workingDirectory: .relative("."),
            command: "echo web",
            listeningPorts: []
        )
        let branchPath = WorktreeTarget.canonical(branch.path)
        var workspace = WorkspaceConfig(
            name: "Workspace",
            rootDirectory: main.path,
            iconSymbol: "terminal.fill",
            tintHex: "#FF7A59",
            environment: [],
            services: [service]
        )
        workspace.worktreeOverrides = [
            branchPath: [
                service.id.uuidString: WorktreeServiceOverride(
                    ports: [],
                    command: nil,
                    relativeDirectory: nil,
                    environment: [],
                    healthCheck: .none
                )
            ]
        ]
        let actualInstanceID = WorktreeTarget.instanceID(
            workspaceID: workspace.id,
            serviceID: service.id,
            path: branchPath
        )
        let store = FakeConfigurationStore(result: .success(config(workspaces: [workspace])))
        let supervisor = FakeSupervisor(failingStopIDs: [actualInstanceID])
        let trasher = FakeWorktreeLogTrasher()
        let appState = AppState(
            configurationStore: store,
            supervisor: supervisor,
            shellEnvironment: FakeShellEnvironment(result: .success([:])),
            logs: FakeLogs(warnings: []),
            worktreeLogTrasher: trasher,
            startsImmediately: false
        )
        appState.start()
        try await waitUntil { appState.isConfigurationReady && appState.isShellEnvironmentReady }
        try await appState.startWorktree(
            workspaceID: workspace.id,
            path: branchPath,
            serviceID: service.id
        )
        try await waitUntil { appState.worktreeInstancePaths[actualInstanceID] == branchPath }
        try git(["worktree", "remove", branch.path], at: main)

        await appState.reconcileRemovedWorktrees()

        XCTAssertNotNil(appState.config.workspaces[0].worktreeOverrides?[branchPath])
        XCTAssertEqual(appState.alert?.kind, .worktreeCleanup)
        let savedConfigurations = await store.savedConfigurations()
        XCTAssertTrue(savedConfigurations.isEmpty)
        let trashCalls = await trasher.calls()
        XCTAssertTrue(trashCalls.isEmpty)
    }

    func testWorktreeCleanupDoesNotRunWhenGitListingFails() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("missing-workspace-\(UUID().uuidString)")
        let removedPath = root.appendingPathComponent("removed").path
        let service = ServiceConfig(
            name: "Web",
            workingDirectory: .relative("."),
            command: "echo web"
        )
        var workspace = WorkspaceConfig(
            name: "Workspace",
            rootDirectory: root.path,
            iconSymbol: "terminal.fill",
            tintHex: "#FF7A59",
            environment: [],
            services: [service]
        )
        workspace.worktreeOverrides = [
            removedPath: [
                service.id.uuidString: WorktreeServiceOverride(
                    ports: [],
                    command: nil,
                    relativeDirectory: nil,
                    environment: [],
                    healthCheck: .none
                )
            ]
        ]
        let store = FakeConfigurationStore(result: .success(config(workspaces: [workspace])))
        let supervisor = FakeSupervisor()
        let trasher = FakeWorktreeLogTrasher()
        let appState = AppState(
            configurationStore: store,
            supervisor: supervisor,
            shellEnvironment: FakeShellEnvironment(result: .success([:])),
            logs: FakeLogs(warnings: []),
            worktreeLogTrasher: trasher,
            startsImmediately: false
        )
        appState.start()
        try await waitUntil { appState.isConfigurationReady && appState.isShellEnvironmentReady }

        await appState.reconcileRemovedWorktrees()

        XCTAssertNotNil(appState.config.workspaces[0].worktreeOverrides?[removedPath])
        let savedConfigurations = await store.savedConfigurations()
        XCTAssertTrue(savedConfigurations.isEmpty)
        let trashCalls = await trasher.calls()
        XCTAssertTrue(trashCalls.isEmpty)
    }

    func testRunningServiceLocksWorkspaceEditsAndRequiresQuitConfirmation() async throws {
        let workspace = workspace()
        let supervisor = FakeSupervisor()
        let appState = makeAppState(configuration: .init(result: .success(config(workspaces: [workspace]))), supervisor: supervisor)

        appState.start()
        try await waitUntil { appState.isConfigurationReady }
        await supervisor.emit(.init(workspaceID: workspace.id, serviceID: workspace.services[0].id, state: .running(runID: UUID())))
        try await waitUntil { appState.isEditingLocked(workspaceID: workspace.id) }

        XCTAssertEqual(appState.aggregateStatus, .ready)
        guard case let .confirmationRequired(active) = await appState.prepareToQuit() else {
            return XCTFail("Expected running services to require quit confirmation")
        }
        XCTAssertEqual(active.map(\.serviceID), [workspace.services[0].id])

        await supervisor.emit(.init(workspaceID: workspace.id, serviceID: workspace.services[0].id, state: .stopped))
        try await waitUntil { !appState.isEditingLocked(workspaceID: workspace.id) }
        let quitResult = await appState.prepareToQuit()
        XCTAssertEqual(quitResult, .immediate)
    }

    func testSaveRecoversFromConfigurationWarningWithoutBlockingSettings() async throws {
        let store = FakeConfigurationStore(result: .failure(FakeError.configuration))
        let appState = makeAppState(configuration: store)
        let repaired = config(workspaces: [])

        appState.start()
        try await waitUntil { appState.alert?.kind == .configurationRecovery }
        await appState.save(repaired)

        XCTAssertTrue(appState.isConfigurationReady)
        XCTAssertEqual(appState.config, repaired)
        XCTAssertNil(appState.alert)
        let savedConfigurations = await store.savedConfigurations()
        XCTAssertEqual(savedConfigurations, [repaired])
    }

    func testConfigurationEventsAreSerializedAndAppliedToLatestSnapshot() async throws {
        let originalWorkspace = workspace()
        let store = FakeConfigurationStore(result: .success(config(workspaces: [originalWorkspace])))
        let appState = makeAppState(configuration: store)
        let gate = ConfigurationEventGate()
        appState.start()
        try await waitUntil { appState.isConfigurationReady && appState.isShellEnvironmentReady }

        var renamedWorkspace = originalWorkspace
        renamedWorkspace.name = "Renamed"
        let first = Task {
            try await appState.applyConfigurationEvent(.upsertWorkspace(renamedWorkspace)) { _, _ in
                await gate.wait()
            }
        }
        await gate.waitUntilEntered()

        var preferences = PreferencesConfig.default
        preferences.logFileCount = 7
        let second = Task {
            try await appState.applyConfigurationEvent(.updatePreferences(preferences))
        }
        await Task.yield()
        let savesWhileBlocked = await store.savedConfigurations()
        XCTAssertTrue(savesWhileBlocked.isEmpty)

        await gate.release()
        _ = try await first.value
        _ = try await second.value

        let saves = await store.savedConfigurations()
        XCTAssertEqual(saves.count, 2)
        XCTAssertEqual(saves[0].workspaces[0].name, "Renamed")
        XCTAssertEqual(saves[1].workspaces[0].name, "Renamed")
        XCTAssertEqual(saves[1].preferences.logFileCount, 7)
    }

    func testStartWaitingOnFailedConfigurationEventIsCancelled() async throws {
        let configuredWorkspace = workspace()
        let supervisor = FakeSupervisor()
        let appState = makeAppState(
            configuration: .init(result: .success(config(workspaces: [configuredWorkspace]))),
            supervisor: supervisor
        )
        let gate = ConfigurationEventGate()
        appState.start()
        try await waitUntil { appState.isConfigurationReady && appState.isShellEnvironmentReady }

        var renamedWorkspace = configuredWorkspace
        renamedWorkspace.name = "Will fail"
        let event = Task {
            try await appState.applyConfigurationEvent(.upsertWorkspace(renamedWorkspace)) { _, _ in
                await gate.wait()
                throw FakeError.configuration
            }
        }
        await gate.waitUntilEntered()
        let start = Task {
            await appState.startAll(workspaceID: configuredWorkspace.id)
        }
        await Task.yield()
        let startsWhileBlocked = await supervisor.startedWorkspaceIDs()
        XCTAssertTrue(startsWhileBlocked.isEmpty)

        await gate.release()
        _ = try? await event.value
        _ = await start.value

        let startsAfterFailure = await supervisor.startedWorkspaceIDs()
        XCTAssertTrue(startsAfterFailure.isEmpty)
        XCTAssertEqual(appState.config.workspaces[0].name, configuredWorkspace.name)
    }

    func testSuccessfulBackupRecoveryIsVisibleWithoutBlockingServiceConfiguration() async throws {
        let recovered = config(workspaces: [])
        let diagnosticStore = DiagnosticConfigurationStore(
            result: .init(
                configuration: recovered,
                source: .backup(preservedCorruptURL: URL(fileURLWithPath: "/tmp/config.json.corrupt-test"))
            )
        )
        let appState = AppState(
            configurationStore: diagnosticStore,
            supervisor: FakeSupervisor(),
            shellEnvironment: FakeShellEnvironment(result: .success([:])),
            logs: FakeLogs(warnings: []),
            startsImmediately: false
        )

        appState.start()
        try await waitUntil { appState.alert?.kind == .configurationRecovery }

        XCTAssertTrue(appState.isConfigurationReady)
        XCTAssertEqual(appState.config, recovered)
        XCTAssertTrue(appState.alert?.message.contains("config.json.bak") == true)
    }

    func testStartupResolvesAndRefreshesConfiguredShellPath() async throws {
        let configuredPath = "/opt/homebrew/bin/zsh"
        let refresher = ControlledShellEnvironmentRefresher()
        await refresher.resolve(path: configuredPath, with: .success(resolution(path: configuredPath)))
        let appState = makeAppState(
            configuration: .init(result: .success(config(workspaces: [], shellPath: configuredPath))),
            shellRefresher: refresher
        )

        appState.start()
        try await waitUntil { appState.isShellEnvironmentReady }

        XCTAssertEqual(appState.resolvedShellPath, configuredPath)
        let requestedPaths = await refresher.requestedPaths()
        XCTAssertEqual(requestedPaths, [configuredPath])
    }

    func testChangedShellBlocksStartsUntilRefreshSucceeds() async throws {
        let oldPath = "/bin/zsh"
        let newPath = "/opt/devbar/zsh"
        let workspace = workspace()
        let refresher = ControlledShellEnvironmentRefresher()
        await refresher.resolve(path: oldPath, with: .success(resolution(path: oldPath)))
        let supervisor = FakeSupervisor()
        let appState = makeAppState(
            configuration: .init(result: .success(config(workspaces: [workspace], shellPath: oldPath))),
            supervisor: supervisor,
            shellRefresher: refresher
        )
        appState.start()
        try await waitUntil { appState.isShellEnvironmentReady }

        let saveTask = Task {
            await appState.save(config(workspaces: [workspace], shellPath: newPath))
        }
        try await waitUntilRequested(newPath, by: refresher)
        XCTAssertTrue(appState.isShellEnvironmentRefreshing)
        XCTAssertEqual(appState.config.preferences.shellPath, oldPath)
        await appState.startAll(workspaceID: workspace.id)
        let startsWhileRefreshing = await supervisor.startedWorkspaceIDs()
        XCTAssertEqual(startsWhileRefreshing, [])

        await refresher.resolve(path: newPath, with: .success(resolution(path: newPath)))
        await saveTask.value
        XCTAssertTrue(appState.isShellEnvironmentReady)
        XCTAssertEqual(appState.resolvedShellPath, newPath)

        await appState.startAll(workspaceID: workspace.id)
        let startsAfterRefresh = await supervisor.startedWorkspaceIDs()
        XCTAssertEqual(startsAfterRefresh, [workspace.id])
    }

    func testOlderFailedRefreshCannotOverwriteNewShellSuccess() async throws {
        let oldPath = "/bin/zsh"
        let firstPath = "/opt/first/zsh"
        let latestPath = "/opt/latest/zsh"
        let refresher = ControlledShellEnvironmentRefresher()
        await refresher.resolve(path: oldPath, with: .success(resolution(path: oldPath)))
        let appState = makeAppState(
            configuration: .init(result: .success(config(workspaces: [], shellPath: oldPath))),
            shellRefresher: refresher
        )
        appState.start()
        try await waitUntil { appState.isShellEnvironmentReady }

        let firstSave = Task {
            await appState.save(config(workspaces: [], shellPath: firstPath))
        }
        try await waitUntilRequested(firstPath, by: refresher)
        let latestSave = Task {
            await appState.save(config(workspaces: [], shellPath: latestPath))
        }
        try await waitUntilRequested(latestPath, by: refresher)

        await refresher.resolve(path: latestPath, with: .success(resolution(path: latestPath)))
        await latestSave.value
        await refresher.resolve(path: firstPath, with: .failure(FakeError.shell))
        await firstSave.value

        XCTAssertEqual(appState.config.preferences.shellPath, latestPath)
        XCTAssertEqual(appState.resolvedShellPath, latestPath)
        XCTAssertTrue(appState.isShellEnvironmentReady)
        XCTAssertNotEqual(appState.alert?.kind, .shellEnvironment)
    }

    func testFailedDraftShellRefreshIsNotPersisted() async throws {
        let oldPath = "/bin/zsh"
        let invalidPath = "/missing/zsh"
        let refresher = ControlledShellEnvironmentRefresher()
        await refresher.resolve(path: oldPath, with: .success(resolution(path: oldPath)))
        await refresher.resolve(path: invalidPath, with: .failure(FakeError.shell))
        let store = FakeConfigurationStore(result: .success(config(workspaces: [], shellPath: oldPath)))
        let appState = makeAppState(configuration: store, shellRefresher: refresher)
        appState.start()
        try await waitUntil { appState.isShellEnvironmentReady }

        await appState.save(config(workspaces: [], shellPath: invalidPath))

        XCTAssertEqual(appState.config.preferences.shellPath, oldPath)
        XCTAssertEqual(appState.resolvedShellPath, oldPath)
        XCTAssertTrue(appState.isShellEnvironmentReady)
        XCTAssertEqual(appState.alert?.kind, .shellEnvironment)
        let savedConfigurations = await store.savedConfigurations()
        XCTAssertTrue(savedConfigurations.isEmpty)
    }

    private func makeAppState(
        configuration: FakeConfigurationStore = .init(result: .success(.empty)),
        supervisor: FakeSupervisor = .init(),
        shell: FakeShellEnvironment = .init(result: .success([:])),
        shellRefresher: (any ShellEnvironmentRefreshing)? = nil,
        logs: FakeLogs = .init(warnings: [])
    ) -> AppState {
        AppState(
            configurationStore: configuration,
            supervisor: supervisor,
            shellEnvironment: shell,
            shellEnvironmentRefresher: shellRefresher,
            logs: logs,
            startsImmediately: false
        )
    }

    private func workspace() -> WorkspaceConfig {
        WorkspaceConfig(
            name: "Workspace",
            rootDirectory: "/tmp",
            iconSymbol: "terminal.fill",
            tintHex: "#FF7A59",
            environment: [],
            services: [
                ServiceConfig(name: "Web", workingDirectory: .absolute("/tmp"), command: "npm run dev")
            ]
        )
    }

    private func config(workspaces: [WorkspaceConfig], shellPath: String = "") -> AppConfig {
        var preferences = PreferencesConfig.default
        preferences.shellPath = shellPath
        return AppConfig(workspaces: workspaces, preferences: preferences)
    }

    private func resolution(path: String) -> ZshResolution {
        ZshResolution(path: path, source: .shellEnvironment, warning: nil)
    }

    private func git(_ arguments: [String], at path: URL) throws {
        let process = Process()
        let errorPipe = Pipe()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/git")
        process.arguments = [
            "-C", path.path,
            "-c", "user.name=DevBar Test",
            "-c", "user.email=fixture@example.invalid",
            "-c", "core.hooksPath=/dev/null",
            "-c", "commit.gpgSign=false"
        ] + arguments
        process.standardOutput = FileHandle.nullDevice
        process.standardError = errorPipe
        try process.run()
        let errorData = errorPipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else {
            let message = String(decoding: errorData, as: UTF8.self)
            throw WorktreeError.invalid("git \(arguments.joined(separator: " ")) failed: \(message)")
        }
    }

    private func waitUntil(
        timeout: Duration = .seconds(1),
        _ predicate: @escaping @MainActor () -> Bool
    ) async throws {
        let clock = ContinuousClock()
        let deadline = clock.now + timeout
        while !predicate() {
            guard clock.now < deadline else { throw FakeError.timeout }
            await Task.yield()
        }
    }

    private func waitUntilRequested(
        _ path: String,
        by refresher: ControlledShellEnvironmentRefresher,
        timeout: Duration = .seconds(1)
    ) async throws {
        let clock = ContinuousClock()
        let deadline = clock.now + timeout
        while !(await refresher.requestedPaths()).contains(path) {
            guard clock.now < deadline else { throw FakeError.timeout }
            await Task.yield()
        }
    }
}

private enum FakeError: Error, LocalizedError {
    case configuration
    case shell
    case timeout

    var errorDescription: String? {
        switch self {
        case .configuration: "Configuration could not be recovered."
        case .shell: "Shell refresh failed."
        case .timeout: "Timed out waiting for app state."
        }
    }
}

private actor ConfigurationEventGate {
    private var entered = false
    private var enteredWaiters: [CheckedContinuation<Void, Never>] = []
    private var releaseWaiters: [CheckedContinuation<Void, Never>] = []

    func wait() async {
        entered = true
        enteredWaiters.forEach { $0.resume() }
        enteredWaiters.removeAll()
        await withCheckedContinuation { continuation in
            releaseWaiters.append(continuation)
        }
    }

    func waitUntilEntered() async {
        if entered { return }
        await withCheckedContinuation { continuation in
            enteredWaiters.append(continuation)
        }
    }

    func release() {
        releaseWaiters.forEach { $0.resume() }
        releaseWaiters.removeAll()
    }
}

private actor ControlledShellEnvironmentRefresher: ShellEnvironmentRefreshing {
    private var queuedResults: [String: Result<ZshResolution, Error>] = [:]
    private var continuations: [String: [CheckedContinuation<ZshResolution, Error>]] = [:]
    private var requests: [String] = []

    func refreshShellEnvironment(preferences: PreferencesConfig) async throws -> ZshResolution {
        let path = preferences.shellPath.trimmingCharacters(in: .whitespacesAndNewlines)
        requests.append(path)
        if let result = queuedResults.removeValue(forKey: path) {
            return try result.get()
        }
        return try await withCheckedThrowingContinuation { continuation in
            continuations[path, default: []].append(continuation)
        }
    }

    func resolve(path: String, with result: Result<ZshResolution, Error>) {
        guard var waiting = continuations.removeValue(forKey: path), !waiting.isEmpty else {
            queuedResults[path] = result
            return
        }
        let continuation = waiting.removeFirst()
        if !waiting.isEmpty { continuations[path] = waiting }
        continuation.resume(with: result)
    }

    func requestedPaths() -> [String] { requests }
}

private actor FakeConfigurationStore: ConfigurationStoring {
    private let result: Result<AppConfig, Error>
    private var saves: [AppConfig] = []

    init(result: Result<AppConfig, Error>) {
        self.result = result
    }

    func load() throws -> AppConfig {
        try result.get()
    }

    func save(_ config: AppConfig) {
        saves.append(config)
    }

    func savedConfigurations() -> [AppConfig] { saves }
}

private actor DiagnosticConfigurationStore: ConfigurationStoring, ConfigurationLoadDiagnosing {
    private let result: ConfigurationLoadResult

    init(result: ConfigurationLoadResult) {
        self.result = result
    }

    func load() -> AppConfig { result.configuration }
    func loadResult() -> ConfigurationLoadResult { result }
    func save(_: AppConfig) {}
}

private actor FakeShellEnvironment: ShellEnvironmentProviding {
    private let result: Result<[String: String], Error>
    private var calls = 0

    init(result: Result<[String: String], Error>) {
        self.result = result
    }

    func cachedOrRefresh() throws -> [String: String] {
        calls += 1
        return try result.get()
    }

    func callCount() -> Int { calls }
}

private actor FakeLogs: LogWarningProviding {
    private let suppliedWarnings: [LogStoreWarning]
    private var recordedWorktreeLogPaths: [UUID: String] = [:]

    init(warnings: [LogStoreWarning]) {
        suppliedWarnings = warnings
    }

    func warnings() -> [LogStoreWarning] { suppliedWarnings }

    func recordWorktreeLogPath(workspaceID _: UUID, instanceID: UUID, path: String) {
        recordedWorktreeLogPaths[instanceID] = path
    }

    func worktreeLogPaths(in _: AppConfig) -> [UUID: String] {
        recordedWorktreeLogPaths
    }
}

private actor FakeWorktreeLogTrasher: WorktreeLogTrashing {
    struct Call: Equatable, Sendable {
        let workspaceID: UUID
        let serviceIDs: [UUID]
        let path: String
    }

    private var recordedCalls: [Call] = []

    func trashWorktreeLogs(
        workspaceID: UUID,
        serviceIDs: [UUID],
        path: String,
        configuration _: AppConfig
    ) async throws -> Int {
        recordedCalls.append(Call(workspaceID: workspaceID, serviceIDs: serviceIDs, path: path))
        return serviceIDs.count
    }

    func calls() -> [Call] { recordedCalls }
}

private actor FakeWorktreeSetupState: WorktreeSetupStateStoring {
    struct ClearCall: Equatable, Sendable {
        let workspaceID: UUID
        let worktreePath: String
    }

    private var calls: [ClearCall] = []

    func isPrepared(scopeID _: UUID, fingerprint _: String) -> Bool { false }

    func markPrepared(scopeID _: UUID, fingerprint _: String, workspaceID _: UUID, worktreePath _: String) {}

    func clear(workspaceID: UUID, worktreePath: String) {
        calls.append(.init(workspaceID: workspaceID, worktreePath: worktreePath))
    }

    func clearedCalls() -> [ClearCall] { calls }
}

private actor FakeSupervisor: ProcessSupervising {
    private var stateContinuations: [UUID: AsyncStream<ServiceRuntime>.Continuation] = [:]
    private var eventContinuations: [UUID: AsyncStream<SupervisedServiceRuntimeEvent>.Continuation] = [:]
    private var stateHistory: [ServiceRuntime] = []
    private var starts: [UUID] = []
    private var startedServices: [UUID] = []
    private var launchConfigurations: [ServiceConfig] = []
    private var launchPreparations: [WorktreePreparation?] = []
    private var preparationCalls: [PreparationCall] = []
    private var stops: [UUID] = []
    private var stoppedServices: [UUID] = []
    private let failingStopIDs: Set<UUID>

    struct PreparationCall: Equatable, Sendable {
        let workspaceID: UUID
        let service: ServiceConfig
        let workingDirectory: String
        let preparation: WorktreePreparation
    }

    init(failingStopIDs: Set<UUID> = []) {
        self.failingStopIDs = failingStopIDs
    }

    func start(
        service: ServiceConfig,
        workspace: WorkspaceConfig,
        preferences _: PreferencesConfig,
        preparation: WorktreePreparation?
    ) {
        starts.append(workspace.id)
        startedServices.append(service.id)
        launchConfigurations.append(service)
        launchPreparations.append(preparation)
        emit(.init(workspaceID: workspace.id, serviceID: service.id, state: .running(runID: UUID())))
    }

    func prepare(
        service: ServiceConfig,
        workspace: WorkspaceConfig,
        preferences _: PreferencesConfig,
        preparation: WorktreePreparation
    ) async throws {
        let workingDirectory: String
        switch service.workingDirectory {
        case let .relative(path):
            workingDirectory = URL(fileURLWithPath: workspace.rootDirectory)
                .appendingPathComponent(path)
                .standardizedFileURL.path
        case let .absolute(path):
            workingDirectory = path
        }
        preparationCalls.append(.init(
            workspaceID: workspace.id,
            service: service,
            workingDirectory: workingDirectory,
            preparation: preparation
        ))
    }

    func stop(serviceID: UUID) {
        stops.append(serviceID)
        stoppedServices.append(serviceID)
        let state: ServiceState = failingStopIDs.contains(serviceID) ? .failed(.unexpectedExit) : .stopped
        emit(.init(workspaceID: workspaceContaining(serviceID: serviceID), serviceID: serviceID, state: state))
    }

    func stateUpdates() -> AsyncStream<ServiceRuntime> {
        let id = UUID()
        let history = stateHistory
        return AsyncStream<ServiceRuntime>(bufferingPolicy: .unbounded) { continuation in
            stateContinuations[id] = continuation
            history.forEach { _ = continuation.yield($0) }
            continuation.onTermination = { [weak self] _ in
                Task { await self?.removeStateContinuation(id) }
            }
        }
    }

    func runtimeEvents() -> AsyncStream<SupervisedServiceRuntimeEvent> {
        let id = UUID()
        return AsyncStream<SupervisedServiceRuntimeEvent>(bufferingPolicy: .unbounded) { continuation in
            eventContinuations[id] = continuation
            continuation.onTermination = { [weak self] _ in
                Task { await self?.removeEventContinuation(id) }
            }
        }
    }

    func startAll(workspace: WorkspaceConfig, preferences _: PreferencesConfig) {
        starts.append(workspace.id)
    }

    func stopAll(workspaceID: UUID) {
        stops.append(workspaceID)
    }

    func emit(_ runtime: ServiceRuntime) {
        stateHistory.removeAll { $0.serviceID == runtime.serviceID }
        stateHistory.append(runtime)
        for continuation in stateContinuations.values { continuation.yield(runtime) }
    }

    func startedWorkspaceIDs() -> [UUID] { starts }
    func startedServiceIDs() -> [UUID] { startedServices }
    func startedConfigurations() -> [ServiceConfig] { launchConfigurations }
    func startedPreparations() -> [WorktreePreparation?] { launchPreparations }
    func stoppedWorkspaceIDs() -> [UUID] { stops }
    func stoppedServiceIDs() -> [UUID] { stoppedServices }
    func preparationInvocations() -> [PreparationCall] { preparationCalls }

    private func removeStateContinuation(_ id: UUID) { stateContinuations[id] = nil }
    private func removeEventContinuation(_ id: UUID) { eventContinuations[id] = nil }

    private func workspaceContaining(serviceID: UUID) -> UUID {
        stateHistory.first { $0.serviceID == serviceID }?.workspaceID ?? UUID()
    }
}
