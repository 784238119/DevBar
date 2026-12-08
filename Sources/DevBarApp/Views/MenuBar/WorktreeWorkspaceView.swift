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
    }

    private var targetList: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text("运行目录").font(.caption).foregroundStyle(.secondary).padding(.leading, 8)
            ForEach(targets) { entry in
                let active = hasRunningServices(at: entry)
                let canStart = workspace.services.contains(where: \.includeInStartAll)
                    && workspace.services.filter(\.includeInStartAll).allSatisfy {
                        entry.isDefault || workspace.worktreeRule(for: $0.id, at: entry.path) != nil
                    }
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
            allowsStart: path == nil || target?.available == true,
            disabledLogs: disabledLogs
        )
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
        case .starting, .running, .ready, .unready, .stopping: true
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

    private func start(_ serviceID: UUID?, at path: String?) async {
        error = nil
        do {
            if let path { try await appState.startWorktree(workspaceID: workspace.id, path: path, serviceID: serviceID) }
            else if let serviceID {
                if let error = await appState.start(serviceID: serviceID, workspaceID: workspace.id) { throw error }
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
}
