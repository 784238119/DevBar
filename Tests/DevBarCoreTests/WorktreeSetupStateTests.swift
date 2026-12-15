import Foundation
import XCTest
@testable import DevBarCore

final class WorktreeSetupStateTests: XCTestCase {
    func testFileBackedStorePersistsAndClearsPreparedScopes() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let paths = AppPaths(applicationSupport: root.appendingPathComponent("Application Support/DevBar"))
        defer { try? FileManager.default.removeItem(at: root) }
        let workspaceID = UUID()
        let worktreePath = root.appendingPathComponent("worktree").path
        let scopeID = UUID()

        let first = WorktreeSetupStateStore(paths: paths)
        let initiallyPrepared = await first.isPrepared(scopeID: scopeID, fingerprint: "v1")
        XCTAssertFalse(initiallyPrepared)

        await first.markPrepared(
            scopeID: scopeID,
            fingerprint: "v1",
            workspaceID: workspaceID,
            worktreePath: worktreePath
        )

        let reloaded = WorktreeSetupStateStore(paths: paths)
        let prepared = await reloaded.isPrepared(scopeID: scopeID, fingerprint: "v1")
        let staleFingerprint = await reloaded.isPrepared(scopeID: scopeID, fingerprint: "v2")
        XCTAssertTrue(prepared)
        XCTAssertFalse(staleFingerprint)

        await reloaded.clear(workspaceID: workspaceID, worktreePath: worktreePath)
        let afterClear = WorktreeSetupStateStore(paths: paths)
        let cleared = await afterClear.isPrepared(scopeID: scopeID, fingerprint: "v1")
        XCTAssertFalse(cleared)
    }

    func testCorruptStateFileFallsBackAndIsOverwritten() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let paths = AppPaths(applicationSupport: root.appendingPathComponent("Application Support/DevBar"))
        try FileManager.default.createDirectory(at: paths.applicationSupport, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        try Data("not-json".utf8).write(to: paths.worktreeSetupStateURL)

        let store = WorktreeSetupStateStore(paths: paths)
        let scopeID = UUID()
        let before = await store.isPrepared(scopeID: scopeID, fingerprint: "v1")
        XCTAssertFalse(before)

        await store.markPrepared(
            scopeID: scopeID,
            fingerprint: "v1",
            workspaceID: UUID(),
            worktreePath: root.appendingPathComponent("worktree").path
        )
        let reloaded = WorktreeSetupStateStore(paths: paths)
        let after = await reloaded.isPrepared(scopeID: scopeID, fingerprint: "v1")
        XCTAssertTrue(after)
    }

    func testInMemoryStoreSharesCompletionAcrossServicesInSameDirectory() async {
        let store = InMemoryWorktreeSetupStateStore()
        let scopeID = UUID()
        let workspaceID = UUID()
        let path = "/tmp/devbar-worktree"

        await store.markPrepared(scopeID: scopeID, fingerprint: "v1", workspaceID: workspaceID, worktreePath: path)
        let prepared = await store.isPrepared(scopeID: scopeID, fingerprint: "v1")
        XCTAssertTrue(prepared)

        await store.clear(workspaceID: workspaceID, worktreePath: path)
        let cleared = await store.isPrepared(scopeID: scopeID, fingerprint: "v1")
        XCTAssertFalse(cleared)
    }
}
