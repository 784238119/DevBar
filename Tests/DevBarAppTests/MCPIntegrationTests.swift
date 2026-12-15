import Darwin
import DevBarCore
import Foundation
import MCP
import XCTest
@testable import DevBar

@MainActor
final class MCPIntegrationTests: XCTestCase {
    func testDefaultAndTwoWorktreesRunAndLogIndependently() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let main = root.appendingPathComponent("main")
        let branch = root.appendingPathComponent("branch with spaces")
        let detached = root.appendingPathComponent("detached")
        try FileManager.default.createDirectory(at: main, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        func git(_ arguments: String...) throws {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/usr/bin/git")
            process.arguments = ["-C", main.path, "-c", "user.name=DevBar Test", "-c", "user.email=fixture@example.invalid",
                                 "-c", "core.hooksPath=/dev/null", "-c", "commit.gpgSign=false"] + arguments
            process.standardOutput = FileHandle.nullDevice
            process.standardError = FileHandle.nullDevice
            try process.run()
            process.waitUntilExit()
            XCTAssertEqual(process.terminationStatus, 0, "\(arguments)")
        }
        try git("init", "--initial-branch=main")
        try git("commit", "--allow-empty", "-m", "fixture")
        try git("worktree", "add", "-b", "fixture", branch.path)
        try git("worktree", "add", "--detach", detached.path)
        let directories = [main, branch, detached].map { WorktreeTarget.canonical($0.path) }
        var ports: [Int] = []
        while ports.count < 3 {
            let port = try unusedLoopbackPort()
            if !ports.contains(port) { ports.append(port) }
        }
        func environment(_ port: Int) -> [EnvironmentEntry] { [.init(key: "PORT", value: String(port))] }
        func health(_ port: Int) -> HealthCheckConfig { .tcp(host: "127.0.0.1", port: port) }
        let service = ServiceConfig(name: "Web", workingDirectory: .relative("."),
                                    command: "pwd; exec /usr/bin/python3 -m http.server \"$PORT\" --bind 127.0.0.1",
                                    environment: environment(ports[0]), healthCheck: health(ports[0]))
        var workspace = WorkspaceConfig(name: "Worktree Fixture", rootDirectory: directories[0],
                                        iconSymbol: "terminal.fill", tintHex: "#FF7A59", environment: [], services: [service])
        let unrelated = ServiceConfig(name: "Other Service", workingDirectory: .relative("."), command: "echo other",
                                      includeInStartAll: false)
        workspace.services.append(unrelated)
        let unrelatedHealth = HealthCheckConfig.tcp(host: "unrelated.invalid", port: 9000)
        func override(_ port: Int) -> WorktreeServiceOverride {
            .init(ports: [port], command: nil, relativeDirectory: nil, environment: environment(port), healthCheck: health(port))
        }
        workspace.worktreeOverrides = [
            directories[1]: [
                service.id.uuidString: override(ports[1]),
                unrelated.id.uuidString: .init(ports: [9000], command: nil, relativeDirectory: nil,
                                               environment: [], healthCheck: unrelatedHealth)
            ],
            directories[2]: [service.id.uuidString: override(ports[1])]
        ]
        let paths = AppPaths(applicationSupport: root)
        let logs = LogStore(paths: paths)
        var preferences = PreferencesConfig.default
        preferences.logDirectory = root.appendingPathComponent("logs").path
        preferences.sigintGraceSeconds = 1
        preferences.sigtermGraceSeconds = 1
        let supervisor = ProcessSupervisor(
            runner: RunnerClient(), zshResolver: FixtureZshResolver(),
            environmentProviderFactory: FixtureEnvironmentFactory(), logStore: logs
        )
        let healthResolver = FixtureHealthPortResolver()
        let appState = AppState(
            configurationStore: FixtureConfigStore(config: AppConfig(workspaces: [workspace], preferences: preferences)),
            supervisor: supervisor, shellEnvironment: FixtureShellEnvironment(),
            shellEnvironmentRefresher: FixtureShellRefresher(), logs: logs,
            resolveHealthPort: { await healthResolver.resolve($0) }
        )
        let handler = MCPToolHandler(appState: appState, supervisor: supervisor, logStore: logs)
        let ids = directories.map { AppState.instanceID(service.id, workspace: workspace, path: $0) }
        let base: [String: Value] = ["workspace_id": .string(workspace.id.uuidString), "service_id": .string(service.id.uuidString)]
        func call(_ name: String, at index: Int? = nil) async -> CallTool.Result {
            var args = base
            if let index { args["worktree_path"] = .string(directories[index]) }
            return await handler.call(.init(name: name, arguments: args))
        }
        func wait(for id: UUID, ready: Bool) async throws {
            let deadline = ContinuousClock.now.advanced(by: .seconds(12))
            while ContinuousClock.now < deadline {
                let state = await supervisor.state(for: id)
                if case .ready = state, ready { return }
                if case .stopped = state, !ready { return }
                if case let .failed(error) = state {
                    let index = ids.firstIndex(of: id).map(String.init) ?? "unknown"
                    throw WorktreeError.invalid("Instance \(index) while waiting for \(ready ? "ready" : "stop"): \(error)")
                }
                try await Task.sleep(for: .milliseconds(50))
            }
            throw WorktreeError.invalid("Timed out waiting for instance \(id)")
        }
        do {
            for _ in 0..<100 where !(appState.isConfigurationReady && appState.isShellEnvironmentReady) {
                try await Task.sleep(for: .milliseconds(20))
            }
            let targets = await WorktreeTarget.discover(workspace)
            XCTAssertEqual(Set(targets.map(\.path)), Set(directories))
            XCTAssertEqual(targets.first { $0.path == directories[2] }?.label.count, 8)
            let unconfiguredLogs = LogViewModel(
                services: LogServiceDescriptor.all(in: appState.config), selectedServiceID: UUID(),
                store: logs, openDirectory: { _ in }, deleteHistory: { _ in }
            )
            XCTAssertNil(unconfiguredLogs.selectedService)

            func saveOverride(_ index: Int, _ value: WorktreeServiceOverride) async throws {
                _ = try await appState.applyConfigurationEvent(.setWorktreeOverride(
                    workspaceID: workspace.id, path: directories[index], serviceID: service.id, value: value
                ))
            }
            await healthResolver.blockNextLookup()
            let pending = Task { await call("start_service", at: 1) }
            let deadline = ContinuousClock.now.advanced(by: .seconds(5))
            while !(await healthResolver.isBlocked), ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(10))
            }
            let isBlocked = await healthResolver.isBlocked
            XCTAssertTrue(isBlocked)
            _ = await call("stop_service", at: 1)
            await healthResolver.release()
            let cancelledStart = await pending.value
            XCTAssertEqual(cancelledStart.isError, true)
            try await wait(for: ids[1], ready: false)
            let healthRequests = await healthResolver.requests
            XCTAssertEqual(healthRequests, [health(ports[1])])

            var withoutHealthCheck = appState.config.workspaces[0]
            withoutHealthCheck.services[0].healthCheck = .none
            withoutHealthCheck.services[0].listeningPorts = [ports[0]]
            _ = try await appState.applyConfigurationEvent(.upsertWorkspace(withoutHealthCheck))
            try await saveOverride(1, override(ports[0]))
            let firstBranchStart = await call("start_service", at: 1)
            XCTAssertNotEqual(firstBranchStart.isError, true, "\(firstBranchStart.content)")
            try await wait(for: ids[1], ready: true)
            let defaultConflict = await call("start_service")
            XCTAssertEqual(defaultConflict.isError, true)
            XCTAssertTrue(String(describing: defaultConflict.content).contains("端口 \(ports[0])"))
            _ = await call("stop_service", at: 1)
            try await wait(for: ids[1], ready: false)
            try await saveOverride(1, override(ports[1]))
            _ = try await appState.applyConfigurationEvent(.upsertWorkspace(workspace))

            _ = await call("start_service")
            try await wait(for: ids[0], ready: true)
            let parallelBranchStart = await call("start_service", at: 1)
            XCTAssertNotEqual(parallelBranchStart.isError, true, "\(parallelBranchStart.content)")
            try await wait(for: ids[1], ready: true)
            let conflict = await call("start_service", at: 2)
            XCTAssertEqual(conflict.isError, true)
            let stopped = await supervisor.state(for: ids[2])
            XCTAssertEqual(stopped, .stopped)
            var wrongHealth = override(ports[2])
            wrongHealth.healthCheck = .tcp(host: "localhost.", port: ports[0])
            try await saveOverride(2, wrongHealth)
            let wrongHealthResult = await call("start_service", at: 2)
            XCTAssertEqual(wrongHealthResult.isError, true)
            XCTAssertTrue(String(describing: wrongHealthResult.content).contains("健康检查的本地端口"))
            try await saveOverride(2, override(ports[2]))
            let occupied = try boundLoopbackSocket(port: ports[2])
            XCTAssertEqual(listen(occupied, 1), 0)
            let externalConflict = await call("start_service", at: 2)
            close(occupied)
            XCTAssertEqual(externalConflict.isError, true)
            try await appState.startWorktree(workspaceID: workspace.id, path: directories[2])
            try await wait(for: ids[2], ready: true)
            for (index, id) in ids.enumerated() {
                let entries = await logs.readRecent(workspaceID: workspace.id, serviceID: id, limit: 20)
                XCTAssertTrue(entries.contains { $0.text.contains(directories[index]) })
            }
            var missingDirectory = override(ports[1])
            missingDirectory.relativeDirectory = "absent-directory"
            try await saveOverride(1, missingDirectory)
            let rejectedRestart = await call("restart_service", at: 1)
            XCTAssertEqual(rejectedRestart.isError, true)
            try await wait(for: ids[1], ready: true)
            try await saveOverride(1, override(ports[1]))

            let http = URL(string: "http://127.0.0.1:\(ports[1])/")!
            let (_, response) = try await URLSession.shared.data(from: http)
            XCTAssertEqual((response as? HTTPURLResponse)?.statusCode, 200)
            let restarted = await call("restart_service", at: 1)
            XCTAssertNotEqual(restarted.isError, true)
            try await wait(for: ids[1], ready: true)

            _ = await call("stop_service", at: 2)
            try await wait(for: ids[2], ready: false)
            var rule = override(ports[0])
            rule.portEnvironmentVariable = "PORT"
            _ = try await appState.applyConfigurationEvent(
                .setWorktreeOverride(workspaceID: workspace.id, path: nil, serviceID: service.id, value: rule)
            )
            _ = try await appState.applyConfigurationEvent(
                .setWorktreeOverride(workspaceID: workspace.id, path: directories[2], serviceID: service.id, value: nil)
            )
            let nested = detached.appendingPathComponent("nested")
            try FileManager.default.createDirectory(at: nested, withIntermediateDirectories: true)
            var cwdArguments = base
            cwdArguments["cwd"] = .string(root.path)
            let invalidCWD = await handler.call(.init(name: "start_service", arguments: cwdArguments))
            XCTAssertEqual(invalidCWD.isError, true)
            let nestedRepository = main.appendingPathComponent("independent")
            try git("init", nestedRepository.path)
            cwdArguments["cwd"] = .string(nestedRepository.path)
            let nestedRepositoryResult = await handler.call(.init(name: "get_service_status", arguments: cwdArguments))
            XCTAssertEqual(nestedRepositoryResult.isError, true)
            cwdArguments["cwd"] = .string(nested.path)
            let inherited = await handler.call(.init(name: "start_service", arguments: cwdArguments))
            XCTAssertNotEqual(inherited.isError, true, "\(inherited.content)")
            try await wait(for: ids[2], ready: true)
            let inheritedPort = try XCTUnwrap(appState.listeningPorts(for: ids[2])?.first)
            XCTAssertNotEqual(inheritedPort, ports[0])
            let inheritedURL = try XCTUnwrap(URL(string: "http://127.0.0.1:\(inheritedPort)/"))
            let (_, inheritedResponse) = try await URLSession.shared.data(from: inheritedURL)
            XCTAssertEqual((inheritedResponse as? HTTPURLResponse)?.statusCode, 200)
            XCTAssertTrue(LogServiceDescriptor.all(in: appState.config, worktreeInstancePaths: appState.worktreeInstancePaths)
                .contains { $0.serviceID == ids[2] })
            try FileManager.default.removeItem(at: nested)
            try git("worktree", "remove", detached.path)
            let visibleTargets = await appState.worktreeTargets(for: appState.config.workspaces[0])
            XCTAssertEqual(visibleTargets.first { $0.path == directories[2] }?.available, false)
            let reopenedLogs = LogStore(paths: paths)
            let restored = await reopenedLogs.worktreeLogPaths(in: appState.config)
            XCTAssertEqual(restored[ids[2]], directories[2])
            let restoredEntries = await reopenedLogs.readRecent(workspaceID: workspace.id, serviceID: ids[2], limit: 20)
            XCTAssertTrue(restoredEntries.contains { $0.text.contains(directories[2]) })
            XCTAssertTrue(LogServiceDescriptor.all(in: appState.config, worktreeInstancePaths: restored)
                .contains { $0.serviceID == ids[2] })
            let unavailable = await call("start_service", at: 2)
            XCTAssertEqual(unavailable.isError, true)
            let removedStop = await call("stop_service", at: 2)
            XCTAssertNotEqual(removedStop.isError, true, "\(removedStop.content)")
            try await wait(for: ids[2], ready: false)
            try await wait(for: ids[0], ready: true)
            try await wait(for: ids[1], ready: true)

            let restart = Task { await call("restart_service", at: 1) }
            let stoppingDeadline = ContinuousClock.now.advanced(by: .seconds(5))
            while ContinuousClock.now < stoppingDeadline {
                if case .stopping = await supervisor.state(for: ids[1]) { break }
                try await Task.sleep(for: .milliseconds(10))
            }
            _ = await call("stop_service", at: 1)
            let cancelled = await restart.value
            XCTAssertEqual(cancelled.isError, true)
            XCTAssertTrue(String(describing: cancelled.content).contains("重启已取消"))
            try await wait(for: ids[1], ready: false)
            let allHealthRequests = await healthResolver.requests
            XCTAssertFalse(allHealthRequests.contains(unrelatedHealth))
            _ = await call("stop_service")
            try await wait(for: ids[0], ready: false)

            var batchWorkspace = appState.config.workspaces[0]
            batchWorkspace.services[1] = ServiceConfig(id: unrelated.id, name: "Fixed", workingDirectory: .relative("."),
                                                       command: service.command, environment: environment(ports[2]),
                                                       healthCheck: health(ports[2]))
            _ = try await appState.applyConfigurationEvent(.upsertWorkspace(batchWorkspace))
            _ = try await appState.applyConfigurationEvent(
                .setWorktreeOverride(workspaceID: workspace.id, path: directories[1], serviceID: service.id, value: nil)
            )
            var automatic = override(ports[2])
            automatic.portEnvironmentVariable = "PORT"
            _ = try await appState.applyConfigurationEvent(
                .setWorktreeOverride(workspaceID: workspace.id, path: nil, serviceID: service.id, value: automatic)
            )
            _ = try await appState.applyConfigurationEvent(
                .setWorktreeOverride(workspaceID: workspace.id, path: directories[1], serviceID: unrelated.id, value: override(ports[2]))
            )
            let fixedID = AppState.instanceID(unrelated.id, workspace: workspace, path: directories[1])
            try await appState.startWorktree(workspaceID: workspace.id, path: directories[1])
            try await wait(for: ids[1], ready: true)
            try await wait(for: fixedID, ready: true)
            XCTAssertEqual(appState.listeningPorts(for: fixedID), [ports[2]])
            XCTAssertNotEqual(appState.listeningPorts(for: ids[1]), [ports[2]])
            var switched = appState.config.workspaces[0]
            switched.rootDirectory = directories[1]
            do {
                _ = try await appState.applyConfigurationEvent(.upsertWorkspace(switched))
                XCTFail("Changing the root while linked instances are live should fail")
            } catch let error as WorktreeError {
                XCTAssertEqual(error.localizedDescription, "请先停止此工作区的服务，再切换默认目录。")
            }
            XCTAssertEqual(appState.config.workspaces[0].rootDirectory, directories[0])
        } catch {
            await healthResolver.release()
            await appState.stopAll()
            throw error
        }
        await appState.stopAll()
        for id in ids { try await wait(for: id, ready: false) }
    }

    func testRuntimeStateDefaultsToStoppedAndPersists() {
        let suiteName = "MCPRuntimeStateTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let store = MCPRuntimeStateStore(defaults: defaults)
        XCTAssertFalse(store.wasRunning)

        store.recordRunning(true)
        XCTAssertTrue(MCPRuntimeStateStore(defaults: defaults).wasRunning)

        store.recordRunning(false)
        XCTAssertFalse(MCPRuntimeStateStore(defaults: defaults).wasRunning)
    }

    func testWorktreeSetupCommandRunsOnceBeforeServiceThroughMCP() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let main = root.appendingPathComponent("main")
        let branch = root.appendingPathComponent("branch")
        try FileManager.default.createDirectory(at: main, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        func git(_ arguments: String...) throws {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/usr/bin/git")
            process.arguments = [
                "-C", main.path,
                "-c", "user.name=DevBar Test",
                "-c", "user.email=fixture@example.invalid",
                "-c", "core.hooksPath=/dev/null",
                "-c", "commit.gpgSign=false"
            ] + arguments
            process.standardOutput = FileHandle.nullDevice
            process.standardError = FileHandle.nullDevice
            try process.run()
            process.waitUntilExit()
            XCTAssertEqual(process.terminationStatus, 0, "\(arguments)")
        }
        try git("init", "--initial-branch=main")
        try git("commit", "--allow-empty", "-m", "fixture")
        try git("worktree", "add", "-b", "feature", branch.path)

        let port = try unusedLoopbackPort()
        let health = HealthCheckConfig.tcp(host: "127.0.0.1", port: port)
        let service = ServiceConfig(
            name: "Web",
            workingDirectory: .relative("."),
            command: "exec /usr/bin/python3 -m http.server \"$PORT\" --bind 127.0.0.1",
            environment: [.init(key: "PORT", value: String(port))],
            healthCheck: health,
            listeningPorts: [port]
        )
        let mainPath = WorktreeTarget.canonical(main.path)
        let branchPath = WorktreeTarget.canonical(branch.path)
        var workspace = WorkspaceConfig(
            name: "Worktree Setup Fixture",
            rootDirectory: mainPath,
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
                healthCheck: health,
                setupCommand: "printf x >> setup-count; echo setup-ok"
            )
        ]
        var preferences = PreferencesConfig.default
        preferences.logDirectory = root.appendingPathComponent("logs").path
        preferences.sigintGraceSeconds = 1
        preferences.sigtermGraceSeconds = 1
        let paths = AppPaths(applicationSupport: root)
        let logs = LogStore(paths: paths)
        let setupState = InMemoryWorktreeSetupStateStore()
        let supervisor = ProcessSupervisor(
            runner: RunnerClient(),
            zshResolver: FixtureZshResolver(),
            environmentProviderFactory: FixtureEnvironmentFactory(),
            logStore: logs,
            setupState: setupState
        )
        let appState = AppState(
            configurationStore: FixtureConfigStore(config: AppConfig(workspaces: [workspace], preferences: preferences)),
            supervisor: supervisor,
            shellEnvironment: FixtureShellEnvironment(),
            shellEnvironmentRefresher: FixtureShellRefresher(),
            logs: logs,
            worktreeSetupState: setupState
        )
        let handler = MCPToolHandler(appState: appState, supervisor: supervisor, logStore: logs)
        for _ in 0..<100 where !(appState.isConfigurationReady && appState.isShellEnvironmentReady) {
            try await Task.sleep(for: .milliseconds(20))
        }
        let instanceID = AppState.instanceID(service.id, workspace: workspace, path: branchPath)
        let arguments: [String: Value] = [
            "workspace_id": .string(workspace.id.uuidString),
            "service_id": .string(service.id.uuidString),
            "worktree_path": .string(branchPath)
        ]
        func wait(for target: ServiceState) async throws {
            let deadline = ContinuousClock.now.advanced(by: .seconds(12))
            while ContinuousClock.now < deadline {
                let state = await supervisor.state(for: instanceID)
                if state == target { return }
                if case let .failed(failure) = state { throw WorktreeError.invalid("Service failed: \(failure)") }
                try await Task.sleep(for: .milliseconds(50))
            }
            throw WorktreeError.invalid("Timed out waiting for \(target)")
        }
        func waitForReady() async throws {
            let deadline = ContinuousClock.now.advanced(by: .seconds(12))
            while ContinuousClock.now < deadline {
                let state = await supervisor.state(for: instanceID)
                if case .ready = state { return }
                if case let .failed(failure) = state { throw WorktreeError.invalid("Service failed: \(failure)") }
                try await Task.sleep(for: .milliseconds(50))
            }
            throw WorktreeError.invalid("Timed out waiting for service readiness")
        }
        do {
            let firstStart = await handler.call(.init(name: "start_service", arguments: arguments))
            XCTAssertNotEqual(firstStart.isError, true, "\(firstStart.content)")
            try await waitForReady()
            let countURL = branch.appendingPathComponent("setup-count")
            let mainCountURL = main.appendingPathComponent("setup-count")
            XCTAssertEqual(try String(contentsOf: countURL, encoding: .utf8), "x")
            XCTAssertFalse(FileManager.default.fileExists(atPath: mainCountURL.path))

            let firstStop = await handler.call(.init(name: "stop_service", arguments: arguments))
            XCTAssertNotEqual(firstStop.isError, true, "\(firstStop.content)")
            try await wait(for: .stopped)

            let secondStart = await handler.call(.init(name: "start_service", arguments: arguments))
            XCTAssertNotEqual(secondStart.isError, true, "\(secondStart.content)")
            try await waitForReady()
            XCTAssertEqual(try String(contentsOf: countURL, encoding: .utf8), "x")
            let entries = await logs.readRecent(
                workspaceID: workspace.id,
                serviceID: instanceID,
                limit: 200
            )
            XCTAssertEqual(entries.filter { $0.text.contains("setup-ok") }.count, 1)
        } catch {
            await appState.stopAll()
            throw error
        }
        await appState.stopAll()
        try await wait(for: .stopped)
    }

    func testStartServiceAcceptsOneTimePortAndRejectsOutOfRangePort() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("DevBar-MCP-Port-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let port = try unusedLoopbackPort()
        let service = ServiceConfig(
            name: "Port Fixture",
            workingDirectory: .relative("."),
            command: "echo fixture",
            healthCheck: .tcp(host: "127.0.0.1", port: 3000),
            portEnvironmentVariable: "APP_PORT"
        )
        let workspace = WorkspaceConfig(
            name: "MCP Port Fixture",
            rootDirectory: root.path,
            iconSymbol: "terminal.fill",
            tintHex: "#FF7A59",
            environment: [],
            services: [service]
        )
        let paths = AppPaths(applicationSupport: root)
        let logs = LogStore(paths: paths)
        let runner = FixtureRunner()
        let supervisor = ProcessSupervisor(
            runner: runner,
            zshResolver: FixtureZshResolver(),
            environmentProviderFactory: FixtureEnvironmentFactory(),
            logStore: logs,
            noneRunningDelay: .milliseconds(10)
        )
        let appState = AppState(
            configurationStore: FixtureConfigStore(
                config: AppConfig(workspaces: [workspace], preferences: .default)
            ),
            supervisor: supervisor,
            shellEnvironment: FixtureShellEnvironment(),
            shellEnvironmentRefresher: FixtureShellRefresher(),
            logs: logs
        )
        let handler = MCPToolHandler(appState: appState, supervisor: supervisor, logStore: logs)
        for _ in 0..<100 where !(appState.isConfigurationReady && appState.isShellEnvironmentReady) {
            try await Task.sleep(for: .milliseconds(20))
        }
        let arguments: [String: Value] = [
            "workspace_id": .string(workspace.id.uuidString),
            "service_id": .string(service.id.uuidString)
        ]

        var invalidArguments = arguments
        invalidArguments["port"] = .int(0)
        let invalid = await handler.call(.init(name: "start_service", arguments: invalidArguments))
        XCTAssertEqual(invalid.isError, true)
        XCTAssertTrue(String(describing: invalid.content).contains("1 through 65535"))
        let launchesBeforeValidCall = await runner.launchRequests()
        XCTAssertTrue(launchesBeforeValidCall.isEmpty)

        var validArguments = arguments
        validArguments["port"] = .int(port)
        let started = await handler.call(.init(name: "start_service", arguments: validArguments))
        XCTAssertNotEqual(started.isError, true, "\(started.content)")
        let launchRequests = await runner.launchRequests()
        let launch = try XCTUnwrap(launchRequests.first)
        XCTAssertEqual(launch.environment["APP_PORT"], String(port))
        XCTAssertEqual(appState.listeningPorts(for: service.id), [port])
        await appState.stopAll()
    }

    func testHTTPAndStdioAuthenticationQueriesAndServiceControl() async throws {
        let root = URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
            .appendingPathComponent("DevBar-MCP-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let port = try unusedLoopbackPort()
        var preferences = PreferencesConfig.default
        preferences.mcpPort = port
        let service = ServiceConfig(
            name: "Fixture Service",
            workingDirectory: .relative("."),
            command: "echo fixture"
        )
        let workspace = WorkspaceConfig(
            name: "MCP Fixture",
            rootDirectory: root.path,
            iconSymbol: "terminal.fill",
            tintHex: "#FF7A59",
            environment: [],
            services: [service]
        )
        let config = AppConfig(workspaces: [workspace], preferences: preferences)
        let paths = AppPaths(applicationSupport: root)
        let logs = LogStore(paths: paths)
        let runner = FixtureRunner()
        let supervisor = ProcessSupervisor(
            runner: runner,
            zshResolver: FixtureZshResolver(),
            environmentProviderFactory: FixtureEnvironmentFactory(),
            logStore: logs,
            noneRunningDelay: .milliseconds(10)
        )
        let appState = AppState(
            configurationStore: FixtureConfigStore(config: config),
            supervisor: supervisor,
            shellEnvironment: FixtureShellEnvironment(),
            shellEnvironmentRefresher: FixtureShellRefresher(),
            logs: logs
        )
        for _ in 0..<100 where !(appState.isConfigurationReady && appState.isShellEnvironmentReady) {
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertTrue(appState.isConfigurationReady)
        XCTAssertTrue(appState.isShellEnvironmentReady)

        let runtimeState = FixtureMCPRuntimeStateStore()
        let controller = MCPServiceController(
            appState: appState,
            supervisor: supervisor,
            logStore: logs,
            tokenStore: FixtureTokenStore(),
            runtimeStateStore: runtimeState
        )
        await controller.restoreRunningStateIfNeeded()
        XCTAssertFalse(controller.isRunning)
        runtimeState.wasRunning = true
        await controller.restoreRunningStateIfNeeded()
        XCTAssertTrue(controller.isRunning, controller.errorMessage ?? "No startup details")
        XCTAssertTrue(runtimeState.wasRunning)
        guard controller.isRunning else { return }

        do {
            let initialize = """
            {"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-11-25","capabilities":{},"clientInfo":{"name":"DevBarTests","version":"1.0.0"}}}
            """
            let unauthorized = try await post(initialize, to: controller.endpoint)
            XCTAssertEqual(unauthorized.status, 401)
            let wrongToken = try await post(initialize, to: controller.endpoint, token: "wrong")
            XCTAssertEqual(wrongToken.status, 401)
            let wrongOrigin = try await post(
                initialize, to: controller.endpoint, token: "test-secret-token", origin: "https://example.com"
            )
            XCTAssertEqual(wrongOrigin.status, 403)
            var getRequest = URLRequest(url: URL(string: controller.endpoint)!)
            getRequest.httpMethod = "GET"
            getRequest.setValue("Bearer test-secret-token", forHTTPHeaderField: "Authorization")
            getRequest.setValue("text/event-stream", forHTTPHeaderField: "Accept")
            let (_, getResponse) = try await URLSession.shared.data(for: getRequest)
            XCTAssertEqual((getResponse as? HTTPURLResponse)?.statusCode, 405)
            let missingSession = try await post(
                "{\"jsonrpc\":\"2.0\",\"id\":88,\"method\":\"tools/list\"}",
                to: controller.endpoint, token: "test-secret-token"
            )
            XCTAssertEqual(missingSession.status, 400)

            let handshake = try await post(initialize, to: controller.endpoint, token: "test-secret-token")
            XCTAssertEqual(handshake.status, 200)
            let handshakeResult = handshake.json?["result"] as? [String: Any]
            XCTAssertEqual(handshakeResult?["protocolVersion"] as? String, "2025-11-25")
            let firstSessionID = try XCTUnwrap(handshake.sessionID)

            let notification = try await post(
                "{\"jsonrpc\":\"2.0\",\"method\":\"notifications/initialized\"}",
                to: controller.endpoint, token: "test-secret-token", sessionID: firstSessionID
            )
            XCTAssertEqual(notification.status, 202)

            let listed = try await post(
                "{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"tools/list\"}",
                to: controller.endpoint, token: "test-secret-token", sessionID: firstSessionID
            )
            XCTAssertEqual(listed.status, 200)
            let tools = (listed.json?["result"] as? [String: Any])?["tools"] as? [[String: Any]]
            XCTAssertTrue(tools?.contains(where: { $0["name"] as? String == "restart_service" }) == true)

            let workspaces = try await post(
                "{\"jsonrpc\":\"2.0\",\"id\":3,\"method\":\"tools/call\",\"params\":{\"name\":\"list_workspaces\",\"arguments\":{}}}",
                to: controller.endpoint, token: "test-secret-token", sessionID: firstSessionID
            )
            XCTAssertEqual(workspaces.status, 200)
            let toolResult = workspaces.json?["result"] as? [String: Any]
            let content = toolResult?["content"] as? [[String: Any]]
            XCTAssertTrue((content?.first?["text"] as? String)?.contains("MCP Fixture") == true)

            await logs.append(
                LogEntry(stream: .stdout, text: "hello from fixture\n"),
                workspaceID: workspace.id,
                serviceID: service.id
            )
            let target = "\"workspace_id\":\"\(workspace.id.uuidString)\",\"service_id\":\"\(service.id.uuidString)\""
            let logsResponse = try await post(
                "{\"jsonrpc\":\"2.0\",\"id\":4,\"method\":\"tools/call\",\"params\":{\"name\":\"get_service_logs\",\"arguments\":{\(target)}}}",
                to: controller.endpoint, token: "test-secret-token", sessionID: firstSessionID
            )
            let logsContent = (logsResponse.json?["result"] as? [String: Any])?["content"] as? [[String: Any]]
            XCTAssertTrue((logsContent?.first?["text"] as? String)?.contains("hello from fixture") == true)

            let started = try await post(
                "{\"jsonrpc\":\"2.0\",\"id\":5,\"method\":\"tools/call\",\"params\":{\"name\":\"start_service\",\"arguments\":{\(target)}}}",
                to: controller.endpoint, token: "test-secret-token", sessionID: firstSessionID
            )
            XCTAssertEqual(started.status, 200)
            XCTAssertEqual((started.json?["result"] as? [String: Any])?["isError"] as? Bool, false)
            for _ in 0..<100 {
                if case .running = await supervisor.state(for: service.id) { break }
                try await Task.sleep(for: .milliseconds(20))
            }
            guard case .running = await supervisor.state(for: service.id) else {
                return XCTFail("Fixture service did not reach running state")
            }

            let restarted = try await post(
                "{\"jsonrpc\":\"2.0\",\"id\":6,\"method\":\"tools/call\",\"params\":{\"name\":\"restart_service\",\"arguments\":{\(target)}}}",
                to: controller.endpoint, token: "test-secret-token", sessionID: firstSessionID
            )
            XCTAssertEqual(restarted.status, 200)
            XCTAssertEqual((restarted.json?["result"] as? [String: Any])?["isError"] as? Bool, false)
            let launchCount = await runner.launchCount
            let stopCount = await runner.stopCount
            XCTAssertEqual(launchCount, 2)
            XCTAssertEqual(stopCount, 1)

            let stopped = try await post(
                "{\"jsonrpc\":\"2.0\",\"id\":7,\"method\":\"tools/call\",\"params\":{\"name\":\"stop_service\",\"arguments\":{\(target)}}}",
                to: controller.endpoint, token: "test-secret-token", sessionID: firstSessionID
            )
            XCTAssertEqual(stopped.status, 200)

            let secondHandshake = try await post(initialize, to: controller.endpoint, token: "test-secret-token")
            XCTAssertEqual(secondHandshake.status, 200)
            XCTAssertNotEqual(secondHandshake.sessionID, firstSessionID)

            controller.regenerateToken()
            let revoked = try await post(initialize, to: controller.endpoint, token: "test-secret-token")
            XCTAssertEqual(revoked.status, 401)
            let rotated = try await post(initialize, to: controller.endpoint, token: "replacement-token")
            XCTAssertEqual(rotated.status, 200)

            let activeSessionsBeforeStdio = controller.activeSessionCount
            let stdioResponses = try await callStdioProxy(
                endpoint: controller.endpoint, helperPath: controller.helperPath
            )
            XCTAssertEqual(
                controller.activeSessionCount, activeSessionsBeforeStdio,
                "The stdio proxy must reuse and close the session returned by initialize."
            )
            XCTAssertEqual(stdioResponses.count, 3)
            XCTAssertEqual(
                (stdioResponses.first?["result"] as? [String: Any])?["protocolVersion"] as? String,
                "2025-11-25",
                "stdio responses: \(stdioResponses)"
            )
            let proxiedTools = (stdioResponses[1]["result"] as? [String: Any])?["tools"] as? [[String: Any]]
            XCTAssertTrue(proxiedTools?.contains(where: { $0["name"] as? String == "get_service_logs" }) == true)
            XCTAssertNotNil(stdioResponses[2]["result"])
        } catch {
            await controller.stop()
            throw error
        }
        await controller.stop()
        XCTAssertFalse(controller.isRunning)
        XCTAssertFalse(runtimeState.wasRunning)
    }

    func testCodexOneClickConfigurationPreservesOtherServersAndMigratesAuthorization() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("DevBar-Codex-MCP-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let configURL = root.appendingPathComponent("config.toml")
        let existing = """
        model = "gpt-6-sol"

        [mcp_servers.tabby-mcp]
        url = "http://localhost:6001/mcp"
        enabled = true

        [mcp_servers.devbar]
        url = "http://127.0.0.1:43171/mcp"
        http_headers = {
            "X-Client" = "preserve-me",
            "Authorization" = "Bearer old-token"
        }
        http_headers_helper = "old-helper --mcp-http-headers"
        tool_timeout_sec = 120

        [mcp_servers.tablepro]
        url = "http://127.0.0.1:23508/mcp"
        """
        try Data(existing.utf8).write(to: configURL)

        var didDeleteLegacyCredential = false
        let tokenStore = MCPTokenStore(
            configurationFileURL: configURL,
            legacyKeychainCleanup: { didDeleteLegacyCredential = true }
        )
        try tokenStore.saveToCodexConfiguration(
            token: "new-static-token",
            endpoint: "http://127.0.0.1:43171/mcp"
        )

        XCTAssertEqual(try tokenStore.load(), "new-static-token")
        try tokenStore.deleteLegacyKeychainToken()
        XCTAssertTrue(didDeleteLegacyCredential)

        let saved = try String(contentsOf: configURL, encoding: .utf8)
        XCTAssertTrue(saved.contains("[mcp_servers.tabby-mcp]"))
        XCTAssertTrue(saved.contains("[mcp_servers.tablepro]"))
        XCTAssertTrue(saved.contains("\"X-Client\" = \"preserve-me\""))
        XCTAssertTrue(saved.contains("\"Authorization\" = \"Bearer new-static-token\""))
        XCTAssertFalse(saved.contains("Bearer old-token"))
        XCTAssertEqual(saved.components(separatedBy: "http_headers =").count - 1, 1)
        XCTAssertFalse(saved.contains("http_headers_helper"))
        XCTAssertFalse(saved.contains("bearer_token_env_var"))
        XCTAssertTrue(saved.contains("tool_timeout_sec = 120"))
        XCTAssertTrue(saved.contains("enabled = true"))
        XCTAssertEqual(saved.components(separatedBy: "[mcp_servers.devbar]").count - 1, 1)

        let attributes = try FileManager.default.attributesOfItem(atPath: configURL.path)
        XCTAssertEqual((attributes[.posixPermissions] as? NSNumber)?.intValue, 0o600)
    }

    func testCodexOneClickConfigurationMigratesHeaderSubtable() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("DevBar-Codex-Headers-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let configURL = root.appendingPathComponent("config.toml")
        let existing = """
        [mcp_servers.devbar]
        url = "http://127.0.0.1:43171/mcp"
        tool_timeout_sec = 75

        [mcp_servers.devbar.http_headers]
        "X-Client" = "preserve-me"
        "Authorization" = "Bearer old-token"

        [mcp_servers.tablepro]
        url = "http://127.0.0.1:23508/mcp"
        """
        try Data(existing.utf8).write(to: configURL)

        let tokenStore = MCPTokenStore(configurationFileURL: configURL, legacyKeychainCleanup: {})
        XCTAssertEqual(try tokenStore.load(), "old-token")
        try tokenStore.saveToCodexConfiguration(
            token: "new-static-token",
            endpoint: "http://127.0.0.1:43171/mcp"
        )

        let saved = try String(contentsOf: configURL, encoding: .utf8)
        XCTAssertTrue(saved.contains("\"X-Client\" = \"preserve-me\""))
        XCTAssertTrue(saved.contains("\"Authorization\" = \"Bearer new-static-token\""))
        XCTAssertFalse(saved.contains("Bearer old-token"))
        XCTAssertFalse(saved.contains("[mcp_servers.devbar.http_headers]"))
        XCTAssertTrue(saved.contains("tool_timeout_sec = 75"))
        XCTAssertTrue(saved.contains("[mcp_servers.tablepro]"))
        XCTAssertEqual(try tokenStore.load(), "new-static-token")
    }

    func testHeaderSubtableWithoutExplicitServerTableGetsConfigured() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("DevBar-Codex-Implicit-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let configURL = root.appendingPathComponent("config.toml")
        let existing = """
        [mcp_servers.devbar.http_headers]
        "X-Client" = "preserve-me"

        [mcp_servers.tablepro]
        url = "http://127.0.0.1:23508/mcp"
        """
        try Data(existing.utf8).write(to: configURL)
        let tokenStore = MCPTokenStore(configurationFileURL: configURL, legacyKeychainCleanup: {})

        try tokenStore.saveToCodexConfiguration(
            token: "new-static-token",
            endpoint: "http://127.0.0.1:43171/mcp"
        )

        let saved = try String(contentsOf: configURL, encoding: .utf8)
        XCTAssertTrue(saved.contains("[mcp_servers.devbar]"))
        XCTAssertTrue(saved.contains("\"X-Client\" = \"preserve-me\""))
        XCTAssertTrue(saved.contains("[mcp_servers.tablepro]"))
        XCTAssertFalse(saved.contains("[mcp_servers.devbar.http_headers]"))
        XCTAssertEqual(try tokenStore.load(), "new-static-token")
    }

    func testInlineDevBarServerAtEndOfMCPServersTableIsRejectedWithoutWriting() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("DevBar-Codex-Inline-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let configURL = root.appendingPathComponent("config.toml")
        let existing = """
        [mcp_servers]
        devbar = { url = "http://127.0.0.1:43171/mcp", enabled = true }
        """
        try Data(existing.utf8).write(to: configURL)
        let tokenStore = MCPTokenStore(configurationFileURL: configURL, legacyKeychainCleanup: {})

        XCTAssertThrowsError(try tokenStore.saveToCodexConfiguration(
            token: "new-static-token",
            endpoint: "http://127.0.0.1:43171/mcp"
        ))
        XCTAssertEqual(try String(contentsOf: configURL, encoding: .utf8), existing)
    }

    private func callStdioProxy(endpoint: String, helperPath: String) async throws -> [[String: Any]] {
        let helper = URL(fileURLWithPath: helperPath)
        XCTAssertTrue(FileManager.default.isExecutableFile(atPath: helper.path))
        let commands = [
            "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"initialize\",\"params\":{\"protocolVersion\":\"2025-11-25\",\"capabilities\":{},\"clientInfo\":{\"name\":\"StdioTest\",\"version\":\"1.0.0\"}}}",
            "{\"jsonrpc\":\"2.0\",\"method\":\"notifications/initialized\"}",
            "{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"tools/list\"}",
            "{\"jsonrpc\":\"2.0\",\"id\":3,\"method\":\"tools/call\",\"params\":{\"name\":\"get_current_time\",\"arguments\":{}}}"
        ].joined(separator: "\n") + "\n"
        let data = try await Task.detached(priority: .utility) { () throws -> Data in
            let process = Process()
            process.executableURL = helper
            var environment = ProcessInfo.processInfo.environment
            environment["DEVBAR_MCP_URL"] = endpoint
            environment["DEVBAR_MCP_TOKEN"] = "replacement-token"
            process.environment = environment
            let input = Pipe()
            let output = Pipe()
            process.standardInput = input
            process.standardOutput = output
            process.standardError = Pipe()
            try process.run()
            input.fileHandleForWriting.write(Data(commands.utf8))
            try input.fileHandleForWriting.close()
            process.waitUntilExit()
            guard process.terminationStatus == 0 else { throw ProxyTestError.exit(process.terminationStatus) }
            return output.fileHandleForReading.readDataToEndOfFile()
        }.value
        return try String(decoding: data, as: UTF8.self)
            .split(separator: "\n")
            .map { line in
                try XCTUnwrap(JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any])
            }
    }

    private func post(
        _ json: String,
        to endpoint: String,
        token: String? = nil,
        origin: String? = nil,
        sessionID: String? = nil
    ) async throws -> (status: Int, json: [String: Any]?, sessionID: String?) {
        var request = URLRequest(url: URL(string: endpoint)!)
        request.httpMethod = "POST"
        request.httpBody = Data(json.utf8)
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("application/json, text/event-stream", forHTTPHeaderField: "Accept")
        request.setValue("2025-11-25", forHTTPHeaderField: "MCP-Protocol-Version")
        if let token { request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization") }
        if let origin { request.setValue(origin, forHTTPHeaderField: "Origin") }
        if let sessionID { request.setValue(sessionID, forHTTPHeaderField: "Mcp-Session-Id") }
        let (data, response) = try await URLSession.shared.data(for: request)
        let http = try XCTUnwrap(response as? HTTPURLResponse)
        let decoded = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        return (http.statusCode, decoded, http.value(forHTTPHeaderField: "Mcp-Session-Id"))
    }

    private func unusedLoopbackPort() throws -> Int {
        let descriptor = try boundLoopbackSocket()
        defer { close(descriptor) }
        var address = sockaddr_in()
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        let found = withUnsafeMutablePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                getsockname(descriptor, $0, &length)
            }
        }
        guard found == 0 else { throw PortError.lookupFailed }
        return Int(UInt16(bigEndian: address.sin_port))
    }

    private func boundLoopbackSocket(port: Int = 0) throws -> Int32 {
        let descriptor = socket(AF_INET, SOCK_STREAM, 0)
        guard descriptor >= 0 else { throw PortError.socketFailed }
        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = UInt16(port).bigEndian
        address.sin_addr = in_addr(s_addr: inet_addr("127.0.0.1"))
        let bound = withUnsafePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.bind(descriptor, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard bound == 0 else {
            close(descriptor)
            throw PortError.bindFailed
        }
        return descriptor
    }
}

private actor FixtureConfigStore: ConfigurationStoring {
    let config: AppConfig
    init(config: AppConfig) { self.config = config }
    func load() -> AppConfig { config }
    func save(_ config: AppConfig) {}
}

private actor FixtureShellEnvironment: ShellEnvironmentProviding {
    func cachedOrRefresh() -> [String: String] { [:] }
    func refresh() -> [String: String] { [:] }
}

private actor FixtureShellRefresher: ShellEnvironmentRefreshing {
    func refreshShellEnvironment(preferences: PreferencesConfig) -> ZshResolution {
        ZshResolution(path: "/bin/zsh", source: .fallback, warning: nil)
    }
}

private struct FixtureZshResolver: ZshResolving {
    func resolve(environment: [String: String]) throws -> ZshResolution {
        ZshResolution(path: "/bin/zsh", source: .fallback, warning: nil)
    }
}

private struct FixtureEnvironmentFactory: ShellEnvironmentProvidingFactory {
    func makeProvider(zshPath: String) -> any ShellEnvironmentProviding {
        FixtureShellEnvironment()
    }
}

private actor FixtureRunner: RunnerControlling {
    private var launched: [UUID] = []
    private var stopped: [UUID] = []
    private var requests: [RunnerLaunchRequest] = []
    private var streams: [UUID: AsyncStream<ServiceRuntimeEvent>.Continuation] = [:]

    var launchCount: Int { launched.count }
    var stopCount: Int { stopped.count }

    func launch(_ request: RunnerLaunchRequest) -> AsyncStream<ServiceRuntimeEvent> {
        launched.append(request.runID)
        requests.append(request)
        return AsyncStream { continuation in
            streams[request.runID] = continuation
            continuation.yield(.runner(.started(runID: request.runID, pid: 123, pgid: 123)))
        }
    }

    func stop(runID: UUID) {
        stopped.append(runID)
        streams[runID]?.yield(.runner(.exited(runID: runID, code: 0, signal: nil)))
        streams[runID]?.finish()
    }

    func launchRequests() -> [RunnerLaunchRequest] { requests }
}

private struct FixtureTokenStore: MCPTokenProviding {
    var configurationPath: String { "/tmp/DevBar-MCP-tests/config.toml" }
    func load() throws -> String? { "test-secret-token" }
    func generate() throws -> String { "replacement-token" }
    func saveToCodexConfiguration(token: String, endpoint: String) throws {}
    func deleteLegacyKeychainToken() throws {}
}

@MainActor
private final class FixtureMCPRuntimeStateStore: MCPRuntimeStateStoring {
    var wasRunning: Bool

    init(wasRunning: Bool = false) {
        self.wasRunning = wasRunning
    }

    func recordRunning(_ running: Bool) {
        wasRunning = running
    }
}

private enum PortError: Error {
    case socketFailed
    case bindFailed
    case lookupFailed
}

private actor FixtureHealthPortResolver {
    private(set) var requests: [HealthCheckConfig] = []
    private var shouldBlock = false
    private var continuation: CheckedContinuation<Void, Never>?
    var isBlocked: Bool { continuation != nil }

    func blockNextLookup() { shouldBlock = true }

    func resolve(_ health: HealthCheckConfig) async -> Int? {
        requests.append(health)
        if shouldBlock {
            shouldBlock = false
            await withCheckedContinuation { continuation = $0 }
        }
        return WorktreeTarget.localPort(health)
    }

    func release() {
        shouldBlock = false
        continuation?.resume()
        continuation = nil
    }
}

private enum ProxyTestError: Error {
    case exit(Int32)
}
