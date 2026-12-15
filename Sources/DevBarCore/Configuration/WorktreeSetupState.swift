import Foundation

public protocol WorktreeSetupStateStoring: Sendable {
    func isPrepared(scopeID: UUID, fingerprint: String) async -> Bool
    func markPrepared(scopeID: UUID, fingerprint: String, workspaceID: UUID, worktreePath: String) async
    func clear(workspaceID: UUID, worktreePath: String) async
}

public actor InMemoryWorktreeSetupStateStore: WorktreeSetupStateStoring {
    private struct Record: Equatable, Sendable {
        let fingerprint: String
        let workspaceID: UUID
        let worktreePath: String
    }

    private var records: [UUID: Record] = [:]

    public init() {}

    public func isPrepared(scopeID: UUID, fingerprint: String) -> Bool {
        records[scopeID]?.fingerprint == fingerprint
    }

    public func markPrepared(scopeID: UUID, fingerprint: String, workspaceID: UUID, worktreePath: String) {
        records[scopeID] = Record(
            fingerprint: fingerprint,
            workspaceID: workspaceID,
            worktreePath: WorktreeTarget.canonical(worktreePath)
        )
    }

    public func clear(workspaceID: UUID, worktreePath: String) {
        let path = WorktreeTarget.canonical(worktreePath)
        records = records.filter { _, record in
            record.workspaceID != workspaceID || record.worktreePath != path
        }
    }
}

public actor WorktreeSetupStateStore: WorktreeSetupStateStoring {
    private struct Record: Codable, Equatable, Sendable {
        let fingerprint: String
        let workspaceID: UUID
        let worktreePath: String
    }

    private let fileURL: URL
    private var records: [String: Record]?

    public init(paths: AppPaths) {
        fileURL = paths.worktreeSetupStateURL
    }

    public func isPrepared(scopeID: UUID, fingerprint: String) -> Bool {
        loadIfNeeded()[scopeID.uuidString]?.fingerprint == fingerprint
    }

    public func markPrepared(scopeID: UUID, fingerprint: String, workspaceID: UUID, worktreePath: String) {
        var current = loadIfNeeded()
        current[scopeID.uuidString] = Record(
            fingerprint: fingerprint,
            workspaceID: workspaceID,
            worktreePath: WorktreeTarget.canonical(worktreePath)
        )
        records = current
        persist(current)
    }

    public func clear(workspaceID: UUID, worktreePath: String) {
        var current = loadIfNeeded()
        let path = WorktreeTarget.canonical(worktreePath)
        let filtered = current.filter { _, record in
            record.workspaceID != workspaceID || record.worktreePath != path
        }
        guard filtered.count != current.count else { return }
        records = filtered
        persist(filtered)
    }

    private func loadIfNeeded() -> [String: Record] {
        if let records { return records }
        let loaded: [String: Record]
        if let data = try? Data(contentsOf: fileURL),
           let decoded = try? JSONDecoder().decode([String: Record].self, from: data) {
            loaded = decoded
        } else {
            loaded = [:]
        }
        records = loaded
        return loaded
    }

    private func persist(_ records: [String: Record]) {
        guard let data = try? JSONEncoder().encode(records) else { return }
        do {
            try FileManager.default.createDirectory(
                at: fileURL.deletingLastPathComponent(),
                withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o700]
            )
            try data.write(to: fileURL, options: .atomic)
        } catch {}
    }
}
