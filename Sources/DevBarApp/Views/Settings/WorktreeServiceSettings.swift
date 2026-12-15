import DevBarCore
import SwiftUI

struct WorktreeSettingsPane: View {
    let workspace: WorkspaceConfig
    let appState: AppState
    let openLogs: (UUID) -> Void
    let save: (String?, UUID, WorktreeServiceOverride?) async throws -> Void
    @State private var targets: [WorktreeTarget] = []
    @State private var selectedPath: String?
    @State private var editor: Editor?
    @State private var portStart: PortStartRequest?
    @State private var message: String?
    @State private var working = false

    private struct Editor: Identifiable {
        let id = UUID()
        let target: WorktreeTarget?
        let serviceID: UUID?
    }

    private struct PortStartRequest: Identifiable {
        let id = UUID()
        let service: ServiceConfig
        let target: WorktreeTarget
    }

    private var selected: WorktreeTarget? {
        targets.first { $0.path == selectedPath } ?? targets.first { !$0.isDefault && $0.available } ?? targets.first
    }

    var body: some View {
        HStack(spacing: 0) {
            VStack(alignment: .leading, spacing: 12) {
                HStack {
                    Text("运行目录").font(.system(size: 17, weight: .semibold))
                    Spacer()
                    Menu {
                        Button("项目规则…") { editor = Editor(target: nil, serviceID: nil) }
                        Button("刷新目录") { Task { await refresh() } }
                    } label: {
                        Image(systemName: "ellipsis").frame(width: 24, height: 24)
                    }
                    .menuStyle(.borderlessButton)
                    .menuIndicator(.hidden)
                    .fixedSize()
                    .accessibilityLabel("运行目录操作")
                }
                ScrollView {
                    VStack(spacing: 5) {
                        ForEach(targets) { target in directoryRow(target) }
                    }
                }
                .scrollIndicators(.hidden)
            }
            .padding(16)
            .frame(width: 252)
            .frame(maxHeight: .infinity, alignment: .topLeading)
            Divider()
            if let selected {
                ScrollView {
                    detail(selected)
                        .padding(.horizontal, 19)
                        .padding(.vertical, 17)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ProgressView("正在检测运行目录…").frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .padding(.horizontal, 12)
        .task(id: workspace.rootDirectory) {
            while !Task.isCancelled {
                await refresh()
                try? await Task.sleep(for: .seconds(2))
            }
        }
        .sheet(item: $editor) { editor in
            VStack(alignment: .trailing, spacing: 0) {
                WorktreeServiceSettings(workspace: workspace, target: editor.target, serviceID: editor.serviceID) { id, value in
                    try await save(editor.target?.path, id, value)
                    self.editor = nil
                }
                Button("取消") { self.editor = nil }
                    .keyboardShortcut(.cancelAction)
                    .padding([.trailing, .bottom], 16)
            }
        }
        .sheet(item: $portStart) { request in
            let ruleVariable = workspace.worktreeRule(for: request.service.id, at: request.target.path)?
                .portEnvironmentVariable
            SpecifiedPortStartSheet(
                service: request.service,
                portEnvironmentVariable: ruleVariable ?? request.service.effectivePortEnvironmentVariable
            ) { port in
                start(request.target, serviceID: request.service.id, port: port)
            }
        }
    }

    private func refresh() async {
        let discovered = await appState.worktreeTargets(for: workspace)
        guard !Task.isCancelled else { return }
        if targets != discovered { targets = discovered }
    }

    private func directoryRow(_ target: WorktreeTarget) -> some View {
        let isSelected = target.path == selected?.path
        return Button {
            selectedPath = target.path
            message = nil
        } label: {
            HStack(spacing: 9) {
                Image(systemName: "folder").foregroundStyle(DevBarTheme.accentMiddle)
                Text(target.isDefault ? "主目录" : target.label)
                    .font(.system(size: 13, weight: .medium))
                    .lineLimit(1)
                    .truncationMode(.middle)
                Spacer(minLength: 2)
                let status = directoryStatus(target)
                badge(status.0, color: status.1)
            }
            .padding(.horizontal, 9)
            .frame(height: 41)
            .background(isSelected ? DevBarTheme.accentMiddle.opacity(0.14) : .clear, in: RoundedRectangle(cornerRadius: 8))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(isSelected ? .isSelected : [])
        .help(target.path)
    }

    private func detail(_ target: WorktreeTarget) -> some View {
        let services = workspace.services
        let batch = services.filter(\.includeInStartAll)
        let canStart = target.available && batch.contains { !isActive($0, at: target) }
        return VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 12) {
                Image(systemName: "folder").font(.system(size: 28)).foregroundStyle(DevBarTheme.accentMiddle)
                VStack(alignment: .leading, spacing: 4) {
                    Text(target.isDefault ? "主目录" : target.label)
                        .font(.system(size: 22, weight: .bold))
                        .lineLimit(1)
                        .truncationMode(.middle)
                    Text((target.path as NSString).abbreviatingWithTildeInPath)
                        .font(.system(size: 12))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .help(target.path)
                        .textSelection(.enabled)
                }
                Spacer()
                if services.contains(where: { isActive($0, at: target) }) {
                    Button("停止全部") {
                        perform { await appState.stopServices(services.map { instance($0, at: target) }) }
                    }
                    .disabled(working)
                }
                Button { start(target) } label: {
                    Label("启动全部", systemImage: "play")
                }
                .buttonStyle(SettingsGradientButtonStyle())
                .opacity(canStart && !working ? 1 : 0.45)
                .disabled(!canStart || working)
                .accessibilityIdentifier("settings.worktree.startAll")
            }
            Divider()
            if let message {
                Label(message, systemImage: "exclamationmark.circle")
                    .foregroundStyle(.red).font(.callout).textSelection(.enabled)
            } else if !target.available {
                Label("运行目录已不可用", systemImage: "exclamationmark.circle").foregroundStyle(.orange)
            } else if !services.isEmpty, !target.isDefault {
                Label("未覆盖的服务继承主工作区配置",
                      systemImage: "checkmark.circle")
                    .foregroundStyle(DevBarTheme.textSecondary)
                    .font(.callout)
            }
            if services.isEmpty {
                ContentUnavailableView("尚未添加服务", systemImage: "terminal")
            } else {
                VStack(spacing: 0) {
                    tableLine {
                        Text("服务").frame(maxWidth: .infinity, alignment: .leading)
                        Text("配置来源").frame(width: 88, alignment: .leading)
                        Text("端口").frame(width: 67, alignment: .leading)
                        Text("状态").frame(width: 107, alignment: .leading)
                    }
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(.secondary)
                    .background(DevBarTheme.surfaceStrong.opacity(0.55))
                    ForEach(services) { service in
                        Divider()
                        serviceRow(service, at: target)
                    }
                }
                .background(DevBarTheme.surface.opacity(0.65), in: RoundedRectangle(cornerRadius: 9))
                .clipShape(RoundedRectangle(cornerRadius: 9))
                .overlay(RoundedRectangle(cornerRadius: 9).strokeBorder(DevBarTheme.separator.opacity(0.45)))
                Button("项目规则…") { editor = Editor(target: nil, serviceID: nil) }
                    .buttonStyle(.plain)
                    .foregroundStyle(DevBarTheme.accentMiddle)
                    .accessibilityIdentifier("settings.worktree.rules")
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityIdentifier("settings.worktree.detail")
    }

    private func tableLine<Content: View>(@ViewBuilder _ content: () -> Content) -> some View {
        HStack(spacing: 8, content: content).padding(.horizontal, 12).padding(.vertical, 9)
    }

    private func serviceRow(_ service: ServiceConfig, at target: WorktreeTarget) -> some View {
        let id = instance(service, at: target)
        let status = serviceStatus(service, at: target)
        let override = workspace.worktreeOverrides?[target.path]?[service.id.uuidString]
        let rule = workspace.worktreeRule(for: service.id, at: target.path)
        let actualPorts = appState.listeningPorts(for: id)
        let expectedPorts = target.isDefault ? service.listeningPorts : rule?.ports ?? service.listeningPorts
        let ports = (actualPorts ?? expectedPorts)?.map(String.init).joined(separator: ", ") ?? ""
        return tableLine {
            HStack(spacing: 8) {
                Image(systemName: service.command.contains("java") || service.command.contains("mvn")
                      ? "cup.and.saucer.fill" : "chevron.left.forwardslash.chevron.right")
                    .foregroundStyle(DevBarTheme.accentMiddle)
                    .frame(width: 26, height: 26)
                    .background(DevBarTheme.accentMiddle.opacity(0.10), in: RoundedRectangle(cornerRadius: 6))
                Text(service.name).lineLimit(1)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            Text(target.isDefault ? "服务设置" : override != nil ? "目录覆盖" : rule != nil ? "继承项目规则" : "继承服务设置")
                .foregroundStyle(.secondary).frame(width: 88, alignment: .leading)
            VStack(alignment: .leading, spacing: 2) {
                Text(ports.isEmpty ? "—" : ports).monospacedDigit().lineLimit(1)
                if actualPorts == nil, !ports.isEmpty, !target.isDefault { Text("预计").font(.caption2).foregroundStyle(.secondary) }
            }
            .frame(width: 67, alignment: .leading)
            .help(ports)
            HStack(spacing: 4) {
                badge(status.0, color: status.1)
                Spacer(minLength: 0)
                Menu {
                    if isActive(service, at: target) {
                        Button("停止") { perform { await appState.stop(serviceID: id) } }
                    } else if target.available {
                        Button("启动") { start(target, serviceID: service.id) }.disabled(working)
                        Button("指定端口启动…") {
                            portStart = PortStartRequest(service: service, target: target)
                        }
                        .disabled(working)
                        if workspace.worktreeRule(for: service.id, at: target.path)?.effectiveSetupCommand != nil {
                            Button("重新准备") { prepare(target, serviceID: service.id) }
                                .disabled(working)
                        }
                    }
                    if target.isDefault || appState.knownWorktreeLogPaths[id] != nil || override != nil {
                        Button("查看日志") { openLogs(id) }
                    }
                    if !target.isDefault && target.available {
                        Button("编辑目录覆盖…") { editor = Editor(target: target, serviceID: service.id) }
                        Button("编辑项目规则…") { editor = Editor(target: nil, serviceID: service.id) }
                    }
                } label: {
                    Image(systemName: "ellipsis").frame(width: 16, height: 21)
                }
                .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
                .accessibilityLabel("\(service.name) 操作")
            }
            .frame(width: 107, alignment: .leading)
        }
        .font(.system(size: 12))
    }

    private func badge(_ text: String, color: Color) -> some View {
        HStack(spacing: 4) {
            Circle().fill(color).frame(width: 5, height: 5)
            Text(text).font(.system(size: 10, weight: .semibold)).lineLimit(1)
        }
        .foregroundStyle(color)
        .padding(.horizontal, 7).padding(.vertical, 4)
        .background(color.opacity(0.10), in: Capsule())
        .fixedSize()
    }

    private func instance(_ service: ServiceConfig, at target: WorktreeTarget) -> UUID {
        AppState.instanceID(service.id, workspace: workspace, path: target.path)
    }

    private func isActive(_ service: ServiceConfig, at target: WorktreeTarget) -> Bool {
        switch appState.serviceStates[instance(service, at: target)] ?? .stopped {
        case .stopped, .failed: false
        default: true
        }
    }

    private func directoryStatus(_ target: WorktreeTarget) -> (String, Color) {
        if workspace.services.contains(where: {
            if case .preparing = appState.serviceStates[instance($0, at: target)] ?? .stopped { return true }
            return false
        }) { return ("准备中", .orange) }
        if workspace.services.contains(where: { isActive($0, at: target) }) { return ("运行中", .green) }
        if !target.available { return ("不可用", .secondary) }
        if workspace.services.isEmpty { return ("无服务", .secondary) }
        return ("可启动", DevBarTheme.accentMiddle)
    }

    private func serviceStatus(_ service: ServiceConfig, at target: WorktreeTarget) -> (String, Color) {
        switch appState.serviceStates[instance(service, at: target)] ?? .stopped {
        case .running, .ready: ("运行中", .green)
        case .preparing: ("准备中", .orange)
        case .starting: ("启动中", .orange)
        case .stopping: ("停止中", .orange)
        case .unready: ("等待就绪", .orange)
        case .failed: ("异常", .red)
        case .stopped where !target.available: ("不可用", .secondary)
        case .stopped: ("可启动", DevBarTheme.accentMiddle)
        }
    }

    private func start(_ target: WorktreeTarget, serviceID: UUID? = nil, port: Int? = nil) {
        perform {
            if !target.isDefault {
                try await appState.startWorktree(
                    workspaceID: workspace.id,
                    path: target.path,
                    serviceID: serviceID,
                    port: port
                )
            } else if let serviceID {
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
        }
    }

    private func prepare(_ target: WorktreeTarget, serviceID: UUID) {
        message = nil
        Task { @MainActor in
            do {
                try await appState.prepareWorktree(
                    workspaceID: workspace.id,
                    path: target.path,
                    serviceID: serviceID
                )
            } catch {
                message = error.localizedDescription
            }
        }
    }

    private func perform(_ action: @escaping @MainActor () async throws -> Void) {
        guard !working else { return }
        working = true
        message = nil
        Task {
            defer { working = false }
            do { try await action() }
            catch { message = error.localizedDescription }
        }
    }
}

struct WorktreeServiceSettings: View {
    let workspace: WorkspaceConfig
    let target: WorktreeTarget?
    let serviceID: UUID?
    let compact: Bool
    let save: (UUID, WorktreeServiceOverride?) async throws -> Void
    @State private var selectedID: UUID?

    init(workspace: WorkspaceConfig, target: WorktreeTarget?, serviceID: UUID? = nil, compact: Bool = false,
         save: @escaping (UUID, WorktreeServiceOverride?) async throws -> Void) {
        self.workspace = workspace
        self.target = target
        self.serviceID = serviceID
        self.compact = compact
        self.save = save
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(target?.label ?? "项目启动规则").font(.title2.bold())
            if let target {
                Text(target.path).font(.caption).foregroundStyle(.secondary).textSelection(.enabled)
            }
            if let service = workspace.services.first(where: { $0.id == (serviceID ?? selectedID) }) ?? workspace.services.first {
                if serviceID == nil {
                    Picker("服务", selection: Binding(get: { selectedID ?? service.id }, set: { selectedID = $0 })) {
                        ForEach(workspace.services) { Text($0.name).tag($0.id) }
                    }
                } else {
                    Text(service.name).font(.headline)
                }
                let configured = target.map { workspace.worktreeOverrides?[$0.path]?[service.id.uuidString] }
                    ?? workspace.worktreeRules?[service.id.uuidString]
                let hasOverride = target.map {
                    workspace.worktreeOverrides?[$0.path]?[service.id.uuidString] != nil
                } ?? false
                WorktreeServiceForm(service: service,
                                    value: configured ?? workspace.worktreeRules?[service.id.uuidString],
                                    canReset: target == nil
                                        ? workspace.worktreeRules?[service.id.uuidString] != nil
                                        : hasOverride,
                                    compact: compact, save: save)
                    .id(service.id)
            } else {
                Text("请先为工作区添加服务。")
            }
        }
        .padding(16)
        .frame(idealWidth: 500, maxWidth: 500, alignment: .leading)
    }
}

private struct WorktreeServiceForm: View {
    private enum Health: String, CaseIterable, Identifiable {
        case none = "无", http = "HTTP", tcp = "TCP"
        var id: Self { self }
    }

    let service: ServiceConfig
    let canReset: Bool
    let compact: Bool
    let save: (UUID, WorktreeServiceOverride?) async throws -> Void
    @State private var ports: String
    @State private var noPorts: Bool
    @State private var command: String
    @State private var directory: String
    @State private var environment: String
    @State private var health: Health
    @State private var address: String
    @State private var healthPort: String
    @State private var notice: String?
    @State private var saving = false
    @State private var portVariable: String
    @State private var automaticPort: Bool
    @State private var setupCommand: String

    init(service: ServiceConfig, value: WorktreeServiceOverride?, canReset: Bool, compact: Bool,
         save: @escaping (UUID, WorktreeServiceOverride?) async throws -> Void) {
        self.service = service
        self.canReset = canReset
        self.compact = compact
        self.save = save
        let basePorts = service.listeningPorts ?? []
        _ports = State(initialValue: (value?.ports ?? basePorts).map(String.init).joined(separator: ", "))
        _noPorts = State(initialValue: value?.ports.isEmpty == true || (value == nil && service.listeningPorts == []))
        _portVariable = State(initialValue: value?.portEnvironmentVariable ?? service.effectivePortEnvironmentVariable)
        _automaticPort = State(initialValue: value?.portEnvironmentVariable != nil)
        _command = State(initialValue: value?.command ?? "")
        _directory = State(initialValue: value?.relativeDirectory ?? "")
        _environment = State(initialValue: value?.environment.map { "\($0.key)=\($0.value)" }.joined(separator: "\n") ?? "")
        _setupCommand = State(initialValue: value?.setupCommand ?? "")
        switch value?.healthCheck ?? service.healthCheck {
        case .none:
            _health = State(initialValue: .none)
            _address = State(initialValue: "")
            _healthPort = State(initialValue: "")
        case let .http(url):
            _health = State(initialValue: .http)
            _address = State(initialValue: url.absoluteString)
            _healthPort = State(initialValue: "")
        case let .tcp(host, port):
            _health = State(initialValue: .tcp)
            _address = State(initialValue: host)
            _healthPort = State(initialValue: String(port))
        }
    }

    var body: some View {
        Form {
            if compact {
                actions
                if let notice { Text(notice).font(.caption) }
            }
            Toggle("无监听端口", isOn: $noPorts)
            if !noPorts {
                TextField(automaticPort ? "首选端口" : "TCP 端口（逗号分隔）", text: $ports)
                Toggle("端口占用时自动分配", isOn: $automaticPort)
                if automaticPort {
                    TextField("服务读取的端口环境变量", text: $portVariable)
                }
            }
            TextField("相对工作目录（默认继承）", text: $directory)
            Picker("健康检查", selection: $health) {
                ForEach(Health.allCases) { Text($0.rawValue).tag($0) }
            }
            if health != .none { TextField(health == .http ? "HTTP URL" : "TCP 主机", text: $address) }
            if health == .tcp { TextField("健康检查端口", text: $healthPort) }
            DisclosureGroup("高级设置") {
                TextField("覆盖启动命令（选填）", text: $command)
                TextField("准备命令（选填，例如 npm ci）", text: $setupCommand)
                Text("首次启动此 Worktree 时在服务工作目录执行；成功后不重复，更新锁文件后可点「重新准备」。")
                    .font(.caption).foregroundStyle(.secondary)
                Text("环境变量覆盖，每行填写 KEY=VALUE。").font(.caption).foregroundStyle(.secondary)
                TextEditor(text: $environment).font(.system(.body, design: .monospaced)).frame(height: 70)
            }
            if !compact {
                if let notice { Text(notice).font(.caption) }
                actions
            }
        }
        .textFieldStyle(.roundedBorder)
    }

    private var actions: some View {
        HStack {
            if canReset {
                Button("移除当前配置") {
                    Task {
                        do { try await save(service.id, nil) }
                        catch { notice = error.localizedDescription }
                    }
                }
            }
            Spacer()
            Button("保存配置") { Task { await commit() } }
                .buttonStyle(.borderedProminent)
        }
        .disabled(saving)
    }

    private func commit() async {
        saving = true
        defer { saving = false }
        do {
            let tokens = noPorts ? [] : ports.split(separator: ",", omittingEmptySubsequences: false)
            let parsed = tokens.compactMap { Int($0.trimmingCharacters(in: .whitespaces)) }
            let variable = !noPorts && automaticPort ? portVariable.trimmingCharacters(in: .whitespaces) : nil
            guard noPorts || (!parsed.isEmpty && parsed.count == tokens.count &&
                              Set(parsed).count == parsed.count && parsed.allSatisfy({ (1...65535).contains($0) })) else {
                throw WorktreeError.invalid("请填写有效且不重复的端口，或选择「无监听端口」。")
            }
            if let variable, parsed.count != 1 || variable.range(of: "^[A-Za-z_][A-Za-z0-9_]*$", options: .regularExpression) == nil {
                throw WorktreeError.invalid("自动分配需要一个首选端口和有效的环境变量名。")
            }
            let check: HealthCheckConfig
            switch health {
            case .none: check = .none
            case .http:
                guard let url = URL(string: address), let scheme = url.scheme?.lowercased(), ["http", "https"].contains(scheme),
                      url.host?.isEmpty == false else {
                    throw WorktreeError.invalid("请填写有效的 HTTP 或 HTTPS 地址。")
                }
                check = .http(url)
            case .tcp:
                guard !address.trimmingCharacters(in: .whitespaces).isEmpty,
                      let port = Int(healthPort), (1...65535).contains(port) else {
                    throw WorktreeError.invalid("请填写 TCP 主机和有效端口。")
                }
                check = .tcp(host: address, port: port)
            }
            if let port = await Task.detached(operation: { WorktreeTarget.localPort(check) }).value, !parsed.contains(port) {
                throw WorktreeError.invalid("健康检查的本地端口必须包含在声明的 TCP 端口中。")
            }
            var entries: [EnvironmentEntry] = []
            for line in environment.split(whereSeparator: \.isNewline) {
                guard let equals = line.firstIndex(of: "=") else {
                    throw WorktreeError.invalid("环境变量需按 KEY=VALUE 填写。")
                }
                let key = String(line[..<equals])
                guard key.range(of: "^[A-Za-z_][A-Za-z0-9_]*$", options: .regularExpression) != nil,
                      !entries.contains(where: { $0.key == key }) else {
                    throw WorktreeError.invalid("环境变量名无效或重复。")
                }
                entries.append(EnvironmentEntry(key: key, value: String(line[line.index(after: equals)...])))
            }
            let relative = directory.trimmingCharacters(in: .whitespaces)
            guard !relative.hasPrefix("/"), !relative.split(separator: "/").contains("..") else {
                throw WorktreeError.invalid("请填写 Worktree 内的相对工作目录。")
            }
            let setup = setupCommand.trimmingCharacters(in: .whitespacesAndNewlines)
            try await save(service.id, .init(
                ports: parsed, command: command.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : command,
                relativeDirectory: relative.isEmpty ? nil : relative, environment: entries, healthCheck: check,
                portEnvironmentVariable: variable,
                setupCommand: setup.isEmpty ? nil : setup
            ))
            notice = "配置已保存。"
        } catch {
            notice = error.localizedDescription
        }
    }
}
