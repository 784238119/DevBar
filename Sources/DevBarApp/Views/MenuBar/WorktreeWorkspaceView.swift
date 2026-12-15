import DevBarCore
import SwiftUI

struct WorktreeWorkspaceView: View {
    let workspace: WorkspaceConfig
    let appState: AppState
    let memoryUsage: [UUID: UInt64]
    let initiallyExpanded: Bool
    let openLogs: (UUID) -> Void

    @State private var targets: [WorktreeTarget] = []
    @State private var selectedPath: String?
    @State private var error: String?
    @State private var showsConfiguration = false
    @State private var portStartService: ServiceConfig?

    private var target: WorktreeTarget? {
        guard let selectedPath else { return targets.first }
        return targets.first { $0.path == selectedPath } ?? .unavailable(path: selectedPath)
    }
    private var path: String? { target?.isDefault == false ? target?.path : nil }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            if targets.count > 1 || selectedPath != nil || targets.first?.label.hasPrefix("默认目录 · ") == true {
                targetList
            }
            if showsConfiguration, let target {
                Button("完成配置") { showsConfiguration = false }
                    .padding(.leading, 16)
                WorktreeServiceSettings(workspace: workspace, target: target, compact: true) { id, value in
                    _ = try await appState.applyConfigurationEvent(.setWorktreeOverride(
                        workspaceID: workspace.id, path: target.path, serviceID: id, value: value
                    ))
                }
            } else {
                serviceCard
            }
            if let error {
                Text(error).font(.caption).foregroundStyle(.red).textSelection(.enabled)
                    .padding(.horizontal, 8)
            }
        }
        .task(id: workspace.rootDirectory) {
            while !Task.isCancelled {
                await refreshTargets()
                try? await Task.sleep(for: .seconds(2))
            }
        }
        .onChange(of: selectedPath) { error = nil }
        .sheet(item: $portStartService) { service in
            SpecifiedPortStartSheet(
                service: service,
                portEnvironmentVariable: (
                    workspace.worktreeRule(for: service.id, at: path ?? "")?.portEnvironmentVariable
                        ?? service.effectivePortEnvironmentVariable
                )
            ) { port in
                await start(service.id, at: path, port: port)
            }
        }
    }

    private var targetList: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text("运行目录").font(.caption).foregroundStyle(.secondary).padding(.leading, 8)
            ForEach(targets) { entry in
                let active = hasRunningServices(at: entry)
                let canStart = workspace.services.contains(where: \.includeInStartAll)
                HStack(spacing: 8) {
                    Button {
                        selectedPath = entry.path
                        showsConfiguration = false
                    } label: {
                        Label(entry.isDefault ? "主目录" : entry.label, systemImage: "folder")
                            .lineLimit(1).truncationMode(.middle)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityIdentifier("worktree.target.\(entry.path)")
                    if active {
                        Text("运行中").font(.caption).foregroundStyle(.green)
                        Button {
                            Task { await appState.stopServices(workspace.services.map { id($0, entry.path) }) }
                        } label: { Image(systemName: "stop.fill") }
                        .accessibilityLabel("停止 \(entry.label)")
                    } else if entry.available && canStart {
                        Button {
                            selectedPath = entry.path
                            showsConfiguration = false
                            Task { await start(nil, at: entry.isDefault ? nil : entry.path) }
                        } label: { Image(systemName: "play.fill") }
                        .accessibilityLabel("启动 \(entry.label)")
                    } else if entry.available && !entry.isDefault {
                        Button("需要设置") {
                            selectedPath = entry.path
                            showsConfiguration = true
                        }
                        .font(.caption)
                        .accessibilityIdentifier("worktree.configure")
                    }
                }
                .buttonStyle(.borderless)
                .padding(.horizontal, 8)
                .frame(minHeight: 30)
                .background(entry.path == target?.path ? DevBarTheme.accentMiddle.opacity(0.13) : .clear,
                            in: RoundedRectangle(cornerRadius: 7))
                .help(entry.path)
            }
        }
        .padding(.horizontal, 8)
    }

    private var serviceCard: WorkspaceCardView {
        let startAction: () -> Void = { Task { await start(nil, at: path) } }
        let stopAction: () -> Void = { Task { await stopSelected() } }
        let restartAction: ((UUID) -> Void)? = if path != nil && target?.available == true {
            { id in restart(id) }
        } else {
            nil
        }
        return WorkspaceCardView(
            workspace: displayWorkspace,
            states: appState.serviceStates,
            memoryUsage: memoryUsage,
            initiallyExpanded: initiallyExpanded,
            toggleService: toggle,
            openLogs: openLogs,
            startAll: startAction,
            stopAll: stopAction,
            restartService: restartAction,
            startWithPort: target?.available == true ? { serviceID in
                portStartService = workspace.services.first { id($0, path) == serviceID }
            } : nil,
            prepareService: path != nil && target?.available == true ? { instanceID in
                prepare(instanceID)
            } : nil,
            preparableServiceIDs: preparableServiceIDs,
            allowsStart: path == nil || target?.available == true,
            disabledLogs: disabledLogs
        )
    }

    private var preparableServiceIDs: Set<UUID> {
        guard let path else { return [] }
        return Set(workspace.services.compactMap { service in
            workspace.worktreeRule(for: service.id, at: path)?.effectiveSetupCommand == nil
                ? nil : id(service, path)
        })
    }

    private var disabledLogs: Set<UUID> {
        guard let path else { return [] }
        return Set(workspace.services.filter {
            workspace.worktreeOverrides?[path]?[$0.id.uuidString] == nil && appState.knownWorktreeLogPaths[id($0, path)] == nil
        }.map { id($0, path) })
    }

    private var displayWorkspace: WorkspaceConfig {
        guard let path else { return workspace }
        var display = workspace
        display.services = workspace.services.map { service in
            ServiceConfig(id: id(service, path), name: service.name,
                          workingDirectory: service.workingDirectory, command: service.command)
        }
        return display
    }

    private func refreshTargets() async {
        let discovered = await appState.worktreeTargets(for: workspace)
        if !Task.isCancelled, targets != discovered { targets = discovered }
    }

    private func id(_ service: ServiceConfig, _ path: String?) -> UUID {
        AppState.instanceID(service.id, workspace: workspace, path: path)
    }

    private func hasRunningServices(at target: WorktreeTarget) -> Bool {
        workspace.services.contains { isActive(id($0, target.path)) }
    }

    private func isActive(_ instanceID: UUID) -> Bool {
        switch appState.serviceStates[instanceID] ?? .stopped {
        case .preparing, .starting, .running, .ready, .unready, .stopping: true
        case .stopped, .failed: false
        }
    }

    private func toggle(_ instanceID: UUID) {
        let service = workspace.services.first { id($0, path) == instanceID }
        let currentPath = path
        Task {
            if isActive(instanceID) { await appState.stop(serviceID: instanceID) }
            else if let service { await start(service.id, at: currentPath) }
        }
    }

    private func start(_ serviceID: UUID?, at path: String?, port: Int? = nil) async {
        error = nil
        do {
            if let path {
                try await appState.startWorktree(
                    workspaceID: workspace.id,
                    path: path,
                    serviceID: serviceID,
                    port: port
                )
            }
            else if let serviceID {
                let startError: WorktreeError?
                if let port {
                    startError = await appState.start(
                        serviceID: serviceID,
                        workspaceID: workspace.id,
                        port: port
                    )
                } else {
                    startError = await appState.start(serviceID: serviceID, workspaceID: workspace.id)
                }
                if let startError { throw startError }
            } else if let error = await appState.startAll(workspaceID: workspace.id) {
                throw error
            }
        } catch {
            self.error = error.localizedDescription
            await refreshTargets()
        }
    }

    private func stopSelected() async {
        await appState.stopServices(workspace.services.map { id($0, path) })
    }

    private func restart(_ instanceID: UUID) {
        guard let path, let service = workspace.services.first(where: { id($0, path) == instanceID }) else { return }
        Task {
            do {
                error = nil
                try await appState.restartWorktree(workspaceID: workspace.id, path: path, serviceID: service.id)
            } catch {
                self.error = error.localizedDescription
            }
        }
    }

    private func prepare(_ instanceID: UUID) {
        guard let path,
              let service = workspace.services.first(where: { id($0, path) == instanceID }) else { return }
        Task { @MainActor in
            do {
                error = nil
                try await appState.prepareWorktree(
                    workspaceID: workspace.id,
                    path: path,
                    serviceID: service.id
                )
            } catch {
                self.error = error.localizedDescription
            }
        }
    }
}

struct SpecifiedPortStartSheet: View {
    let service: ServiceConfig
    let portEnvironmentVariable: String
    let start: @MainActor (Int) async -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var portText: String
    @State private var isStarting = false

    init(
        service: ServiceConfig,
        portEnvironmentVariable: String,
        start: @escaping @MainActor (Int) async -> Void
    ) {
        self.service = service
        self.portEnvironmentVariable = portEnvironmentVariable
        self.start = start
        _portText = State(initialValue: service.listeningPorts?.first.map(String.init) ?? "")
    }

    private var port: Int? {
        guard let value = Int(portText), (1...65535).contains(value) else { return nil }
        return value
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            VStack(alignment: .leading, spacing: 5) {
                Text("指定端口启动")
                    .font(.system(size: 20, weight: .bold))
                Text("仅本次生效，不会修改 \(service.name) 的保存配置。")
                    .font(.system(size: 12))
                    .foregroundStyle(DevBarTheme.textSecondary)
            }
            TextField("端口（1–65535）", text: $portText)
                .textFieldStyle(.roundedBorder)
                .accessibilityIdentifier("worktree.customPort")
            Label("端口写入环境变量 \(portEnvironmentVariable)", systemImage: "terminal")
                .font(.system(size: 11))
                .foregroundStyle(DevBarTheme.textSecondary)
            HStack {
                Spacer()
                Button("取消") { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Button("启动") {
                    guard let port else { return }
                    isStarting = true
                    Task {
                        await start(port)
                        isStarting = false
                        dismiss()
                    }
                }
                .buttonStyle(SettingsGradientButtonStyle())
                .keyboardShortcut(.defaultAction)
                .disabled(port == nil || isStarting)
            }
        }
        .padding(22)
        .frame(width: 390)
        .background(DevBarTheme.background)
        .interactiveDismissDisabled(isStarting)
    }
}
