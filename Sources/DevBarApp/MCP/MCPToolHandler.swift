import DevBarCore
import Foundation
import MCP

/// MCP exposes the same live configuration, supervisor and log store used by the UI.
@MainActor
final class MCPToolHandler {
    private let appState: AppState
    private let supervisor: ProcessSupervisor
    private let logStore: LogStore
    private let launchedAt = Date()
    private var restarting = Set<UUID>()

    init(appState: AppState, supervisor: ProcessSupervisor, logStore: LogStore) {
        self.appState = appState
        self.supervisor = supervisor
        self.logStore = logStore
    }

    static var tools: [Tool] {
        let workspaceID: Value = ["type": "string", "format": "uuid", "description": "DevBar workspace UUID"]
        let serviceID: Value = ["type": "string", "format": "uuid", "description": "DevBar service UUID"]
        let path: Value = ["type": "string", "description": "Exact worktree path returned by list_worktrees"]
        let cwd: Value = ["type": "string", "description": "Absolute current directory of the AI task on the Mac running DevBar. Pass it to select that checkout automatically."]
        let port: Value = ["type": "integer", "minimum": 1, "maximum": 65535, "description": "One-time port written to the service's configured port environment variable. It is not saved."]
        let readOnly = Tool.Annotations(readOnlyHint: true, destructiveHint: false, idempotentHint: true, openWorldHint: false)
        let control = Tool.Annotations(readOnlyHint: false, destructiveHint: true, idempotentHint: false, openWorldHint: false)
        return [
            Tool(name: "get_app_info", description: "Get the running DevBar application's version, build, and launch time.", inputSchema: schema(), annotations: readOnly),
            Tool(name: "get_current_time", description: "Get the current time on the Mac running DevBar.", inputSchema: schema(), annotations: readOnly),
            Tool(name: "list_workspaces", description: "List configured DevBar workspaces and their IDs.", inputSchema: schema(), annotations: readOnly),
            Tool(name: "list_worktrees", description: "List Git worktrees and the default directory for a workspace.", inputSchema: schema(properties: ["workspace_id": workspaceID], required: ["workspace_id"]), annotations: readOnly),
            Tool(name: "list_services", description: "List configured services and their current states, optionally within one workspace.", inputSchema: schema(properties: ["workspace_id": workspaceID, "worktree_path": path, "cwd": cwd]), annotations: readOnly),
            Tool(name: "get_service_status", description: "Get one service's current state, run ID, and last start time.", inputSchema: schema(properties: ["workspace_id": workspaceID, "service_id": serviceID, "worktree_path": path, "cwd": cwd], required: ["workspace_id", "service_id"]), annotations: readOnly),
            Tool(name: "get_service_logs", description: "Read up to 200 recent sanitized log records for one service. Logs may contain application secrets.", inputSchema: schema(properties: ["workspace_id": workspaceID, "service_id": serviceID, "worktree_path": path, "cwd": cwd, "limit": ["type": "integer", "minimum": 1, "maximum": 200]], required: ["workspace_id", "service_id"]), annotations: readOnly),
            Tool(name: "start_service", description: "Start one configured service using DevBar's saved command, optionally with a one-time port.", inputSchema: schema(properties: ["workspace_id": workspaceID, "service_id": serviceID, "worktree_path": path, "cwd": cwd, "port": port], required: ["workspace_id", "service_id"]), annotations: control),
            Tool(name: "stop_service", description: "Stop one configured service using DevBar's graceful process-group policy.", inputSchema: schema(properties: ["workspace_id": workspaceID, "service_id": serviceID, "worktree_path": path, "cwd": cwd], required: ["workspace_id", "service_id"]), annotations: control),
            Tool(name: "restart_service", description: "Wait for one service to stop, then start it again using the latest saved configuration.", inputSchema: schema(properties: ["workspace_id": workspaceID, "service_id": serviceID, "worktree_path": path, "cwd": cwd], required: ["workspace_id", "service_id"]), annotations: control)
        ]
    }

    func call(_ params: CallTool.Parameters) async -> CallTool.Result {
        do {
            switch params.name {
            case "get_app_info":
                return try result(AppInfo(
                    name: "DevBar",
                    version: Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "unknown",
                    build: Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "unknown",
                    launchedAt: timestamp(launchedAt)
                ))
            case "get_current_time":
                let now = Date()
                let zone = TimeZone.current
                return try result(TimeInfo(
                    utc: timestamp(now),
                    local: timestamp(now, zone: zone),
                    timeZone: zone.identifier,
                    utcOffsetSeconds: zone.secondsFromGMT(for: now)
                ))
            case "list_workspaces":
                try requireConfiguration()
                return try result(appState.config.workspaces.map {
                    WorkspaceInfo(id: $0.id.uuidString.lowercased(), name: $0.name,
                                  rootDirectory: $0.rootDirectory, serviceCount: $0.services.count)
                })
            case "list_worktrees":
                try requireConfiguration()
                guard let id = try optionalUUID("workspace_id", in: params.arguments),
                      let workspace = appState.config.workspaces.first(where: { $0.id == id }) else {
                    throw ToolError.workspaceNotFound
                }
                return try result(await appState.worktreeTargets(for: workspace))
            case "list_services":
                try requireConfiguration()
                let requestedID = try optionalUUID("workspace_id", in: params.arguments)
                let workspaces = appState.config.workspaces.filter { requestedID == nil || $0.id == requestedID }
                if requestedID != nil, workspaces.isEmpty { throw ToolError.workspaceNotFound }
                if requestedID == nil && (params.arguments?["worktree_path"] != nil || params.arguments?["cwd"] != nil) {
                    throw ToolError.workspaceNotFound
                }
                var services: [ServiceInfo] = []
                for workspace in workspaces {
                    let path = try await requestedPath(params.arguments, in: workspace)
                    try await validate(path, in: workspace)
                    for service in workspace.services {
                        services.append(await describe(service, in: workspace, path: path))
                    }
                }
                return try result(services)
            case "get_service_status":
                let (workspace, service, path) = try await target(from: params.arguments)
                return try result(await describe(service, in: workspace, path: path))
            case "get_service_logs":
                let (workspace, service, path) = try await target(from: params.arguments)
                let requestedLimit: Int
                if let provided = params.arguments?["limit"] {
                    guard let value = provided.intValue else { throw ToolError.invalidLimit }
                    requestedLimit = value
                } else {
                    requestedLimit = 100
                }
                guard (1...200).contains(requestedLimit) else { throw ToolError.invalidLimit }
                let entries = await logStore.readRecent(
                    workspaceID: workspace.id, serviceID: AppState.instanceID(service.id, workspace: workspace, path: path), limit: requestedLimit
                )
                var remainingBytes = 128 * 1_024
                var selected: [LogInfo] = []
                var truncatedEntry = false
                for entry in entries.reversed() {
                    guard remainingBytes > 0 else { break }
                    let utf8 = entry.text.utf8
                    let text: String
                    if utf8.count > remainingBytes {
                        var start = utf8.index(utf8.endIndex, offsetBy: -remainingBytes)
                        while start > utf8.startIndex, (utf8[start] & 0xC0) == 0x80 {
                            utf8.formIndex(before: &start)
                        }
                        text = String(decoding: utf8[start...], as: UTF8.self)
                        truncatedEntry = true
                    } else {
                        text = entry.text
                    }
                    selected.append(LogInfo(timestamp: timestamp(entry.timestamp), stream: entry.stream.rawValue, text: text))
                    remainingBytes -= min(text.utf8.count, remainingBytes)
                    if truncatedEntry { break }
                }
                return try result(LogResult(
                    workspaceID: workspace.id.uuidString.lowercased(),
                    serviceID: service.id.uuidString.lowercased(),
                    worktreePath: path,
                    entries: Array(selected.reversed()),
                    truncated: truncatedEntry || selected.count < entries.count
                ))
            case "start_service":
                let (workspace, service, path) = try await configuredTarget(from: params.arguments)
                try requireStartReady()
                let port = try optionalPort(params.arguments)
                if let path {
                    try await appState.startWorktree(
                        workspaceID: workspace.id,
                        path: path,
                        serviceID: service.id,
                        port: port
                    )
                } else if let port, let error = await appState.start(
                    serviceID: service.id,
                    workspaceID: workspace.id,
                    port: port
                ) {
                    throw error
                } else if port == nil,
                          let error = await appState.start(serviceID: service.id, workspaceID: workspace.id) {
                    throw error
                }
                return try await startResult(service, in: workspace, path: path)
            case "stop_service":
                let (workspace, service, path) = try await target(from: params.arguments)
                let instanceID = AppState.instanceID(service.id, workspace: workspace, path: path)
                await appState.stop(serviceID: instanceID)
                let info = await describe(service, in: workspace, path: path)
                if info.state == "failed" { throw ToolError.stopFailed }
                return try result(info)
            case "restart_service":
                let (workspace, service, path) = try await configuredTarget(from: params.arguments)
                try requireStartReady()
                if let path, path != WorktreeTarget.canonical(workspace.rootDirectory) {
                    try await appState.restartWorktree(workspaceID: workspace.id, path: path, serviceID: service.id)
                    return try await startResult(service, in: workspace, path: path)
                }
                let instanceID = service.id
                guard restarting.insert(instanceID).inserted else { throw ToolError.restartInProgress }
                defer { restarting.remove(service.id) }
                let state = await supervisor.state(for: service.id)
                switch state {
                case .preparing, .starting, .running, .ready, .unready, .stopping:
                    await appState.stop(serviceID: instanceID)
                    let waitSeconds = appState.config.preferences.sigintGraceSeconds
                        + appState.config.preferences.sigtermGraceSeconds + 10
                    let deadline = ContinuousClock.now.advanced(by: .seconds(waitSeconds))
                    while ContinuousClock.now < deadline {
                        let latest = await supervisor.state(for: service.id)
                        if case .stopped = latest { break }
                        if case .failed = latest { throw ToolError.stopFailed }
                        try await Task.sleep(for: .milliseconds(100))
                    }
                    guard case .stopped = await supervisor.state(for: service.id) else {
                        throw ToolError.stopTimedOut
                    }
                case .stopped, .failed:
                    break
                }
                guard appState.config.workspaces.contains(where: {
                    $0.id == workspace.id && $0.services.contains(where: { $0.id == service.id })
                }) else { throw ToolError.serviceNotFound }
                if let path {
                    try await appState.startWorktree(workspaceID: workspace.id, path: path, serviceID: service.id)
                } else if let error = await appState.start(serviceID: service.id, workspaceID: workspace.id) {
                    throw error
                }
                return try await startResult(service, in: workspace, path: path)
            default:
                throw ToolError.unknownTool
            }
        } catch {
            return .init(content: [.text(text: error.localizedDescription, annotations: nil, _meta: nil)], isError: true)
        }
    }

    private static func schema(properties: [String: Value] = [:], required: [String] = []) -> Value {
        ["type": "object", "properties": .object(properties),
         "required": .array(required.map(Value.string)), "additionalProperties": false]
    }

    private func result<T: Codable>(_ payload: T) throws -> CallTool.Result {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let text = String(decoding: try encoder.encode(payload), as: UTF8.self)
        let structured = try Value(payload)
        return CallTool.Result(
            content: [.text(text: text, annotations: nil, _meta: nil)],
            structuredContent: Optional.some(structured),
            isError: false
        )
    }

    private func requireConfiguration() throws {
        guard appState.isConfigurationReady else { throw ToolError.configurationUnavailable }
    }

    private func requireStartReady() throws {
        try requireConfiguration()
        guard appState.isShellEnvironmentReady else { throw ToolError.shellUnavailable }
    }

    private func optionalUUID(_ key: String, in arguments: [String: Value]?) throws -> UUID? {
        guard let value = arguments?[key] else { return nil }
        guard let text = value.stringValue, let id = UUID(uuidString: text) else { throw ToolError.invalidIdentifier }
        return id
    }

    private func optionalPort(_ arguments: [String: Value]?) throws -> Int? {
        guard let value = arguments?["port"] else { return nil }
        guard let port = value.intValue, (1...65535).contains(port) else {
            throw ToolError.invalidPort
        }
        return port
    }

    private func requestedPath(_ arguments: [String: Value]?, in workspace: WorkspaceConfig) async throws -> String? {
        if let value = arguments?["worktree_path"] {
            guard arguments?["cwd"] == nil, let path = value.stringValue, path.hasPrefix("/") else {
                throw WorktreeError.invalid("请提供 worktree_path 或 cwd 其中一项，使用绝对路径。")
            }
            return path
        }
        guard let value = arguments?["cwd"] else { return nil }
        guard let path = value.stringValue, path.hasPrefix("/"),
              let target = await WorktreeTarget.matching(directory: path, in: workspace) else {
            throw WorktreeError.invalid("cwd 不属于此工作区可用的运行目录。")
        }
        return target.path
    }

    private func validate(_ path: String?, in workspace: WorkspaceConfig) async throws {
        if let path, path != WorktreeTarget.canonical(workspace.rootDirectory),
           workspace.worktreeOverrides?[path] == nil,
           !appState.knowsWorktreePath(path, in: workspace),
           !(await WorktreeTarget.discover(workspace)).contains(where: { $0.path == path }) {
            throw WorktreeError.invalid("未找到指定的 Worktree：\(path)")
        }
    }

    private func target(from arguments: [String: Value]?) async throws -> (WorkspaceConfig, ServiceConfig, String?) {
        let target = try await configuredTarget(from: arguments)
        try await validate(target.2, in: target.0)
        return target
    }

    private func configuredTarget(from arguments: [String: Value]?) async throws -> (WorkspaceConfig, ServiceConfig, String?) {
        try requireConfiguration()
        guard let workspaceID = try optionalUUID("workspace_id", in: arguments),
              let serviceID = try optionalUUID("service_id", in: arguments) else {
            throw ToolError.invalidIdentifier
        }
        guard let workspace = appState.config.workspaces.first(where: { $0.id == workspaceID }) else {
            throw ToolError.workspaceNotFound
        }
        guard let service = workspace.services.first(where: { $0.id == serviceID }) else {
            throw ToolError.serviceNotFound
        }
        return (workspace, service, try await requestedPath(arguments, in: workspace))
    }

    private func describe(_ service: ServiceConfig, in workspace: WorkspaceConfig, path: String?) async -> ServiceInfo {
        let instanceID = AppState.instanceID(service.id, workspace: workspace, path: path)
        let runtime = await supervisor.runtime(for: instanceID)
        let state = runtime?.state ?? .stopped
        let stateName: String
        let runID: UUID?
        let detail: String?
        switch state {
        case .stopped:
            (stateName, runID, detail) = ("stopped", nil, nil)
        case let .preparing(id):
            (stateName, runID, detail) = ("starting", id, nil)
        case let .starting(id):
            (stateName, runID, detail) = ("starting", id, nil)
        case let .running(id):
            (stateName, runID, detail) = ("running", id, nil)
        case let .ready(id):
            (stateName, runID, detail) = ("ready", id, nil)
        case let .unready(id, reason):
            (stateName, runID, detail) = ("unready", id, reason)
        case let .stopping(id):
            (stateName, runID, detail) = ("stopping", id, nil)
        case let .failed(failure):
            (stateName, runID, detail) = ("failed", nil, String(describing: failure))
        }
        return ServiceInfo(
            workspaceID: workspace.id.uuidString.lowercased(),
            serviceID: service.id.uuidString.lowercased(),
            workspaceName: workspace.name,
            worktreePath: path,
            name: service.name,
            state: stateName,
            runID: runID?.uuidString.lowercased(),
            lastStartedAt: runtime?.startedAt.map { timestamp($0) },
            listeningPorts: appState.listeningPorts(for: instanceID),
            detail: detail
        )
    }

    private func startResult(_ service: ServiceConfig, in workspace: WorkspaceConfig, path: String?) async throws -> CallTool.Result {
        let info = await describe(service, in: workspace, path: path)
        if info.state == "stopped" || info.state == "failed" || info.state == "stopping" {
            throw ToolError.startFailed(info.detail)
        }
        return try result(info)
    }

    private func timestamp(_ date: Date, zone: TimeZone = TimeZone(secondsFromGMT: 0)!) -> String {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        formatter.timeZone = zone
        return formatter.string(from: date)
    }
}

private struct AppInfo: Codable {
    let name: String
    let version: String
    let build: String
    let launchedAt: String
}

private struct TimeInfo: Codable {
    let utc: String
    let local: String
    let timeZone: String
    let utcOffsetSeconds: Int
}

private struct WorkspaceInfo: Codable {
    let id: String
    let name: String
    let rootDirectory: String
    let serviceCount: Int
}

private struct ServiceInfo: Codable {
    let workspaceID: String
    let serviceID: String
    let workspaceName: String
    let worktreePath: String?
    let name: String
    let state: String
    let runID: String?
    let lastStartedAt: String?
    let listeningPorts: [Int]?
    let detail: String?
}

private struct LogInfo: Codable {
    let timestamp: String
    let stream: String
    let text: String
}

private struct LogResult: Codable {
    let workspaceID: String
    let serviceID: String
    let worktreePath: String?
    let entries: [LogInfo]
    let truncated: Bool
}

private enum ToolError: Error, LocalizedError {
    case configurationUnavailable
    case shellUnavailable
    case workspaceNotFound
    case serviceNotFound
    case invalidIdentifier
    case invalidPort
    case invalidLimit
    case restartInProgress
    case stopFailed
    case stopTimedOut
    case startFailed(String?)
    case unknownTool

    var errorDescription: String? {
        switch self {
        case .configurationUnavailable: "DevBar configuration is not ready."
        case .shellUnavailable: "DevBar's shell environment is not ready."
        case .workspaceNotFound: "Workspace not found. List workspaces to get a current ID."
        case .serviceNotFound: "Service not found in that workspace. List services to get a current ID."
        case .invalidIdentifier: "workspace_id and service_id must be valid UUID strings."
        case .invalidPort: "port must be an integer from 1 through 65535."
        case .invalidLimit: "limit must be an integer from 1 through 200."
        case .restartInProgress: "A restart is already in progress for this service."
        case .stopFailed: "The service failed while stopping; it was not restarted."
        case .stopTimedOut: "The service did not stop before the restart timeout."
        case let .startFailed(detail): "The service did not start. \(detail ?? "Check DevBar service logs and shell readiness.")"
        case .unknownTool: "Unknown DevBar MCP tool."
        }
    }
}
