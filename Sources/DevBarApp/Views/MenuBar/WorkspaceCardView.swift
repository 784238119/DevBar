import DevBarCore
import SwiftUI

struct WorkspaceCardView: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    let workspace: WorkspaceConfig
    let states: [UUID: ServiceState]
    let memoryUsage: [UUID: UInt64]
    let toggleService: (UUID) -> Void
    let openLogs: (UUID) -> Void
    let startAll: () -> Void
    let stopAll: () -> Void
    let restartService: ((UUID) -> Void)?
    let startWithPort: ((UUID) -> Void)?
    let prepareService: ((UUID) -> Void)?
    let preparableServiceIDs: Set<UUID>
    let allowsStart: Bool
    let disabledLogs: Set<UUID>

    @State private var isExpanded: Bool

    init(
        workspace: WorkspaceConfig,
        states: [UUID: ServiceState],
        memoryUsage: [UUID: UInt64],
        initiallyExpanded: Bool,
        toggleService: @escaping (UUID) -> Void,
        openLogs: @escaping (UUID) -> Void,
        startAll: @escaping () -> Void,
        stopAll: @escaping () -> Void,
        restartService: ((UUID) -> Void)? = nil,
        startWithPort: ((UUID) -> Void)? = nil,
        prepareService: ((UUID) -> Void)? = nil,
        preparableServiceIDs: Set<UUID> = [],
        allowsStart: Bool = true,
        disabledLogs: Set<UUID> = []
    ) {
        self.workspace = workspace
        self.states = states
        self.memoryUsage = memoryUsage
        self.toggleService = toggleService
        self.openLogs = openLogs
        self.startAll = startAll
        self.stopAll = stopAll
        self.restartService = restartService
        self.startWithPort = startWithPort
        self.prepareService = prepareService
        self.preparableServiceIDs = preparableServiceIDs
        self.allowsStart = allowsStart
        self.disabledLogs = disabledLogs
        _isExpanded = State(initialValue: initiallyExpanded)
    }

    private var activeCount: Int {
        workspace.services.filter { service in
            switch states[service.id] ?? .stopped {
            case .preparing, .starting, .running, .ready, .unready, .stopping: true
            case .stopped, .failed: false
            }
        }.count
    }

    private var allStopped: Bool { activeCount == 0 }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                Button {
                    withAnimation(.snappy(duration: 0.22)) { isExpanded.toggle() }
                } label: {
                    HStack(spacing: 10) {
                        WorkspaceIconContent(workspace: workspace, fontSize: 16, fontWeight: .semibold)
                            .frame(width: 38, height: 38)
                            .background(
                                LinearGradient(
                                    colors: [Color(devBarHex: workspace.tintHex), DevBarTheme.accentEnd],
                                    startPoint: .topLeading,
                                    endPoint: .bottomTrailing
                                ),
                                in: RoundedRectangle(cornerRadius: 10, style: .continuous)
                            )

                        VStack(alignment: .leading, spacing: 3) {
                            Text(workspace.name)
                                .font(.system(size: 15, weight: .bold))
                                .foregroundStyle(DevBarTheme.textPrimary)
                            Text("\(workspace.services.count) 个服务 · \(allStopped ? "全部已停止" : "\(activeCount) 个运行中")")
                                .font(.system(size: 11))
                                .foregroundStyle(DevBarTheme.textSecondary)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .contentShape(Rectangle())
                }
                .buttonStyle(DevBarPressButtonStyle())

                if isExpanded {
                    Button {
                        allStopped ? startAll() : stopAll()
                    } label: {
                        Image(systemName: allStopped ? "play.fill" : "stop.fill")
                            .font(.system(size: 11, weight: .semibold))
                            .frame(width: 32, height: 32)
                            .contentShape(Rectangle())
                    }
                    .foregroundStyle(allStopped ? DevBarTheme.accentMiddle : Color.red.opacity(0.86))
                    .background(DevBarTheme.surfaceStrong, in: Circle())
                    .overlay(Circle().stroke(DevBarTheme.separator.opacity(0.82), lineWidth: 1))
                    .buttonStyle(DevBarPressButtonStyle())
                    .disabled(allStopped && !allowsStart)
                    .help(allStopped ? "启动此工作区" : "停止此工作区")
                    .accessibilityLabel(allStopped ? "启动全部" : "停止全部")
                    .accessibilityIdentifier("workspace.startAll.\(workspace.id.uuidString)")
                    .animation(reduceMotion ? nil : DevBarTheme.stateAnimation, value: allStopped)
                } else {
                    Image(systemName: "chevron.right")
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundStyle(DevBarTheme.textSecondary)
                        .frame(width: 34, height: 34)
                }
            }
            .padding(16)

            if isExpanded {
                Divider()
                    .overlay(DevBarTheme.separator.opacity(0.7))
                    .padding(.horizontal, 14)

                VStack(spacing: 0) {
                    ForEach(Array(workspace.services.enumerated()), id: \.element.id) { index, service in
                        ServiceRowView(
                            service: service,
                            state: states[service.id] ?? .stopped,
                            residentBytes: memoryUsage[service.id],
                            openLogs: { openLogs(service.id) },
                            toggle: { toggleService(service.id) },
                            allowsStart: allowsStart,
                            allowsLogs: !disabledLogs.contains(service.id)
                        )
                        .contextMenu {
                            if let restartService {
                                Button("重启服务") { restartService(service.id) }
                            }
                            if let startWithPort {
                                Button("指定端口启动…") { startWithPort(service.id) }
                                    .disabled(!allowsStart || isActive(states[service.id] ?? .stopped))
                            }
                            if let prepareService, preparableServiceIDs.contains(service.id) {
                                Button("重新准备") { prepareService(service.id) }
                                    .disabled(!allowsStart || isActive(states[service.id] ?? .stopped))
                            }
                        }
                        if index < workspace.services.count - 1 {
                            Divider()
                                .overlay(DevBarTheme.separator.opacity(0.55))
                                .padding(.leading, 50)
                        }
                    }
                }
                .padding(.horizontal, 16)
            }
        }
        .background(DevBarTheme.surface, in: RoundedRectangle(cornerRadius: DevBarTheme.majorRadius, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: DevBarTheme.majorRadius, style: .continuous)
                .stroke(DevBarTheme.separator.opacity(0.48), lineWidth: 0.75)
        )
        .shadow(color: DevBarTheme.surfaceShadow.opacity(0.72), radius: 16, y: 7)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("workspace.\(workspace.id.uuidString)")
    }

    private func isActive(_ state: ServiceState) -> Bool {
        switch state {
        case .preparing, .starting, .running, .ready, .unready, .stopping: true
        case .stopped, .failed: false
        }
    }
}
