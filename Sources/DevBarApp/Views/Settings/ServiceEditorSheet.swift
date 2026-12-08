import DevBarCore
import SwiftUI

struct ServiceEditorSheet: View {
    @Bindable var viewModel: SettingsViewModel
    let workspaceID: UUID
    private let serviceID: UUID?
    @State private var service: ServiceConfig
    @State private var listeningPorts: String
    @State private var noListeningPorts: Bool

    init(
        viewModel: SettingsViewModel,
        workspaceID: UUID,
        draft: ServiceEditorDraft
    ) {
        self.viewModel = viewModel
        self.workspaceID = workspaceID
        serviceID = draft.serviceID
        _service = State(initialValue: draft.service)
        _listeningPorts = State(initialValue: draft.service.listeningPorts?.map(String.init).joined(separator: ", ") ?? "")
        _noListeningPorts = State(initialValue: draft.service.listeningPorts == [])
    }

    private var locked: Bool { viewModel.isLocked(workspaceID) }
    private var portTokens: [String] {
        listeningPorts.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? [] :
            listeningPorts.components(separatedBy: ",").map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
    }
    private var parsedPorts: [Int] { portTokens.compactMap(Int.init) }
    private var portsValid: Bool {
        noListeningPorts || (parsedPorts.count == portTokens.count && Set(parsedPorts).count == parsedPorts.count &&
            parsedPorts.allSatisfy { (1...65535).contains($0) })
    }
    private var portVariableValid: Bool {
        let value = service.effectivePortEnvironmentVariable
        return value.range(of: "^[A-Za-z_][A-Za-z0-9_]*$", options: .regularExpression) != nil
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                VStack(alignment: .leading, spacing: 3) {
                    Text(serviceID == nil ? "添加服务" : "编辑服务")
                        .font(.system(size: 19, weight: .bold))
                    Text("命令通过非交互 zsh 在前台运行")
                        .font(.system(size: 11))
                        .foregroundStyle(DevBarTheme.textSecondary)
                }
                Spacer()
                Button {
                    viewModel.endServiceEditing()
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .font(.system(size: 20))
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
            }
            .padding(20)

            Divider().overlay(DevBarTheme.separator)

            ScrollView {
                VStack(alignment: .leading, spacing: 13) {
                    basics
                    command
                    environment
                    ports
                    health
                }
                .padding(20)
            }

            Divider().overlay(DevBarTheme.separator)
            HStack {
                if locked {
                    Label("运行中：保存后的配置将在下次启动时生效", systemImage: "arrow.triangle.2.circlepath")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(.orange)
                }
                Spacer()
                Button("取消") {
                    viewModel.endServiceEditing()
                }
                .buttonStyle(SettingsSecondaryButtonStyle())
                Button("保存服务") {
                    var updated = service
                    updated.listeningPorts = noListeningPorts ? [] : (parsedPorts.isEmpty ? nil : parsedPorts)
                    let draft = ServiceEditorDraft(serviceID: serviceID, service: updated)
                    Task {
                        _ = await viewModel.commitServiceEditor(
                            workspaceID: workspaceID,
                            draft: draft
                        )
                        viewModel.endServiceEditing()
                    }
                }
                .buttonStyle(SettingsGradientButtonStyle())
                .disabled(!portsValid || !portVariableValid)
            }
            .padding(.horizontal, 20)
            .frame(height: 60)
        }
        .frame(width: 640, height: 610)
        .background(DevBarTheme.background)
        .accessibilityIdentifier("service.editor")
    }

    private var basics: some View {
        SettingsSectionCard {
            VStack(alignment: .leading, spacing: 11) {
                Label("基本信息", systemImage: "slider.horizontal.3")
                    .font(.system(size: 14, weight: .bold))
                TextField("服务名称", text: $service.name)
                    .textFieldStyle(.roundedBorder)

                HStack(spacing: 10) {
                    Text(directoryText)
                        .font(.system(size: 12, design: .monospaced))
                        .foregroundStyle(DevBarTheme.textSecondary)
                        .lineLimit(1)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, 10)
                    .frame(height: 32)
                        .background(DevBarTheme.surfaceSubtle, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                    Button("选择目录") {
                        Task {
                            service = await viewModel.chooseServiceDirectory(
                                workspaceID: workspaceID,
                                for: service
                            )
                        }
                    }
                }

                Toggle("加入启动全部", isOn: $service.includeInStartAll)
                    .toggleStyle(.switch)

                TextField("端口环境变量", text: portEnvironmentVariable)
                    .textFieldStyle(.roundedBorder)
                    .accessibilityIdentifier("service.portEnvironmentVariable")
                Text("指定端口启动时会写入此变量。留空使用 PORT。")
                    .font(.system(size: 10))
                    .foregroundStyle(portVariableValid ? DevBarTheme.textSecondary : .red)

                TextField("互斥组（选填）", text: mutualExclusionGroup)
                    .textFieldStyle(.roundedBorder)
                    .accessibilityIdentifier("service.mutualExclusionGroup")
                Text("同一工作区内，同名组的服务启动时会自动停止旧实例。")
                    .font(.system(size: 10))
                    .foregroundStyle(DevBarTheme.textSecondary)
            }
        }
    }

    private var command: some View {
        SettingsSectionCard {
            VStack(alignment: .leading, spacing: 10) {
                Label("启动命令", systemImage: "terminal")
                    .font(.system(size: 14, weight: .bold))
                TextEditor(text: $service.command)
                    .font(.system(size: 12, design: .monospaced))
                    .scrollContentBackground(.hidden)
                    .padding(8)
                    .frame(minHeight: 64)
                    .background(DevBarTheme.surface, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                    .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).stroke(DevBarTheme.separator.opacity(0.8)))
                Text("例如：npm run dev 或 mvn spring-boot:run。不要使用需要 TTY 的交互命令。")
                    .font(.system(size: 10))
                    .foregroundStyle(DevBarTheme.textSecondary)
            }
        }
    }

    private var environment: some View {
        SettingsSectionCard {
            VStack(alignment: .leading, spacing: 12) {
                Label("服务环境变量", systemImage: "text.badge.plus")
                    .font(.system(size: 14, weight: .bold))
                EnvironmentEditor(
                    entries: $service.environment,
                    disabled: false,
                    issueForIndex: { _ in nil }
                )
            }
        }
    }

    private var ports: some View {
        SettingsSectionCard {
            VStack(alignment: .leading, spacing: 8) {
                Label("TCP 监听端口", systemImage: "network")
                    .font(.system(size: 14, weight: .bold))
                Toggle("无监听端口", isOn: $noListeningPorts)
                TextField("例如 3000, 3001", text: $listeningPorts)
                    .textFieldStyle(.roundedBorder)
                    .disabled(noListeningPorts)
                    .accessibilityIdentifier("service.listeningPorts")
                Text(portsValid ? "用于检查并行实例的端口冲突。留空时从本地健康检查推断。" :
                    "请输入逗号分隔且互不重复的端口，范围为 1 到 65535。")
                    .font(.caption)
                    .foregroundStyle(portsValid ? DevBarTheme.textSecondary : .red)
            }
        }
    }

    private var health: some View {
        SettingsSectionCard {
            VStack(alignment: .leading, spacing: 11) {
                Label("健康检查", systemImage: "heart.text.square")
                    .font(.system(size: 14, weight: .bold))
                Picker("类型", selection: healthKind) {
                    Text("无").tag(HealthKind.none)
                    Text("HTTP").tag(HealthKind.http)
                    Text("TCP").tag(HealthKind.tcp)
                }
                .pickerStyle(.segmented)

                switch healthKind.wrappedValue {
                case .none:
                    Text("进程持续运行 1 秒后视为运行中。")
                        .font(.system(size: 11))
                        .foregroundStyle(DevBarTheme.textSecondary)
                case .http:
                    TextField("http://127.0.0.1:8080/health", text: httpURL)
                        .textFieldStyle(.roundedBorder)
                case .tcp:
                    HStack {
                        TextField("主机", text: tcpHost)
                            .textFieldStyle(.roundedBorder)
                        TextField("端口", value: tcpPort, format: .number)
                            .textFieldStyle(.roundedBorder)
                            .frame(width: 130)
                    }
                }
            }
        }
    }

    private enum HealthKind: Hashable { case none, http, tcp }

    private var healthKind: Binding<HealthKind> {
        Binding {
            switch service.healthCheck {
            case .none: .none
            case .http: .http
            case .tcp: .tcp
            }
        } set: { kind in
            switch kind {
            case .none: service.healthCheck = .none
            case .http:
                service.healthCheck = .http(URL(string: "http://127.0.0.1:8080/health")!)
            case .tcp:
                service.healthCheck = .tcp(host: "127.0.0.1", port: 8080)
            }
        }
    }

    private var httpURL: Binding<String> {
        Binding {
            if case let .http(url) = service.healthCheck { return url.absoluteString }
            return ""
        } set: { text in
            service.healthCheck = .http(URL(string: text) ?? URL(string: "invalid")!)
        }
    }

    private var tcpHost: Binding<String> {
        Binding {
            if case let .tcp(host, _) = service.healthCheck { return host }
            return ""
        } set: { host in
            let port: Int
            if case let .tcp(_, currentPort) = service.healthCheck {
                port = currentPort
            } else {
                port = 8080
            }
            service.healthCheck = .tcp(host: host, port: port)
        }
    }

    private var tcpPort: Binding<Int> {
        Binding {
            if case let .tcp(_, port) = service.healthCheck { return port }
            return 8080
        } set: { port in
            let host: String
            if case let .tcp(currentHost, _) = service.healthCheck {
                host = currentHost
            } else {
                host = "127.0.0.1"
            }
            service.healthCheck = .tcp(host: host, port: port)
        }
    }

    private var directoryText: String {
        switch service.workingDirectory {
        case let .relative(path): "相对：\(path)"
        case let .absolute(path): "绝对：\(path)"
        }
    }

    private var portEnvironmentVariable: Binding<String> {
        Binding {
            service.effectivePortEnvironmentVariable
        } set: { value in
            let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
            service.portEnvironmentVariable = trimmed.isEmpty ? nil : trimmed
        }
    }

    private var mutualExclusionGroup: Binding<String> {
        Binding {
            service.mutualExclusionGroup ?? ""
        } set: { value in
            let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
            service.mutualExclusionGroup = trimmed.isEmpty ? nil : trimmed
        }
    }
}
