import Foundation
import XCTest
@testable import DevBarCore

final class AppConfigTests: XCTestCase {
    func testAppConfigRoundTripsRelativeAndAbsoluteDirectories() throws {
        let config = AppConfig(
            workspaces: [
                WorkspaceConfig(
                    id: UUID(uuidString: "00000000-0000-0000-0000-000000000001")!,
                    name: "Local APIs",
                    rootDirectory: "/tmp/devbar-workspace",
                    iconSymbol: "terminal.fill",
                    tintHex: "#FF7A59",
                    environment: [.init(key: "MODE", value: "development")],
                    services: [
                        ServiceConfig(
                            id: UUID(uuidString: "00000000-0000-0000-0000-000000000002")!,
                            name: "Web",
                            workingDirectory: .relative("web"),
                            command: "npm run dev",
                            includeInStartAll: true,
                            environment: [.init(key: "PORT", value: "3000")],
                            healthCheck: .http(URL(string: "http://127.0.0.1:3000/health")!)
                        ),
                        ServiceConfig(
                            id: UUID(uuidString: "00000000-0000-0000-0000-000000000003")!,
                            name: "API",
                            workingDirectory: .absolute("/tmp/devbar-api"),
                            command: "./gradlew bootRun",
                            includeInStartAll: false,
                            environment: [],
                            healthCheck: .tcp(host: "127.0.0.1", port: 8080)
                        )
                    ]
                )
            ],
            preferences: .init(
                shellPath: "/bin/zsh",
                logFileSizeMiB: 5,
                logFileCount: 3,
                sigintGraceSeconds: 8,
                sigtermGraceSeconds: 3
            )
        )

        let data = try JSONEncoder().encode(config)
        XCTAssertEqual(try JSONDecoder().decode(AppConfig.self, from: data), config)
        XCTAssertEqual(config.schemaVersion, 1)
    }

    func testEmptyConfigUsesDocumentedDefaults() {
        XCTAssertEqual(AppConfig.empty.schemaVersion, 1)
        XCTAssertTrue(AppConfig.empty.workspaces.isEmpty)
        XCTAssertEqual(
            AppConfig.empty.preferences,
            .init(shellPath: "", logFileSizeMiB: 5, logFileCount: 3, sigintGraceSeconds: 8, sigtermGraceSeconds: 3)
        )
        XCTAssertEqual(
            AppConfig.empty.preferences.logViewerEntryLimit,
            PreferencesConfig.defaultLogViewerEntryLimit
        )
        XCTAssertEqual(AppConfig.empty.preferences.logRetentionDays, 7)
    }

    func testLegacyPreferencesUseDefaultLogViewerEntryLimit() throws {
        let data = try JSONSerialization.data(withJSONObject: [
            "schemaVersion": 1,
            "workspaces": [],
            "preferences": [
                "shellPath": "",
                "logFileSizeMiB": 5,
                "logFileCount": 3,
                "sigintGraceSeconds": 8,
                "sigtermGraceSeconds": 3
            ]
        ])

        let config = try JSONDecoder().decode(AppConfig.self, from: data)

        XCTAssertEqual(
            config.preferences.logViewerEntryLimit,
            PreferencesConfig.defaultLogViewerEntryLimit
        )
        XCTAssertEqual(config.preferences.logRetentionDays, PreferencesConfig.defaultLogRetentionDays)
    }

    func testLegacyServiceWithoutNewOptionalFieldsUsesDefaults() throws {
        let workspaceID = UUID(uuidString: "00000000-0000-0000-0000-000000000001")!
        let serviceID = UUID(uuidString: "00000000-0000-0000-0000-000000000002")!
        let data = try JSONSerialization.data(withJSONObject: [
            "schemaVersion": 1,
            "workspaces": [[
                "id": workspaceID.uuidString,
                "name": "Workspace",
                "rootDirectory": "/tmp",
                "iconSymbol": "terminal.fill",
                "tintHex": "#FF7A59",
                "environment": [],
                "services": [[
                    "id": serviceID.uuidString,
                    "name": "Web",
                    "workingDirectory": ["kind": "relative", "path": "."],
                    "command": "echo web",
                    "includeInStartAll": true,
                    "environment": [],
                    "healthCheck": ["kind": "none"]
                ]]
            ]],
            "preferences": [
                "shellPath": "",
                "logFileSizeMiB": 5,
                "logFileCount": 3,
                "sigintGraceSeconds": 8,
                "sigtermGraceSeconds": 3
            ]
        ])

        let config = try JSONDecoder().decode(AppConfig.self, from: data)
        let service = try XCTUnwrap(config.workspaces.first?.services.first)

        XCTAssertNil(service.mutualExclusionGroup)
        XCTAssertNil(service.portEnvironmentVariable)
        XCTAssertEqual(service.effectivePortEnvironmentVariable, "PORT")
    }

    func testWorktreeOverrideRoundTripsSetupCommandAndLegacyDecodingUsesNil() throws {
        let legacyData = try JSONSerialization.data(withJSONObject: [
            "ports": [3001],
            "environment": [],
            "healthCheck": ["kind": "none"]
        ])
        let legacy = try JSONDecoder().decode(WorktreeServiceOverride.self, from: legacyData)
        XCTAssertNil(legacy.setupCommand)
        XCTAssertNil(legacy.effectiveSetupCommand)

        let configured = WorktreeServiceOverride(
            ports: [3001],
            command: nil,
            relativeDirectory: "web",
            environment: [],
            healthCheck: .none,
            setupCommand: "  npm ci  "
        )
        XCTAssertEqual(configured.effectiveSetupCommand, "npm ci")
        let decoded = try JSONDecoder().decode(
            WorktreeServiceOverride.self,
            from: JSONEncoder().encode(configured)
        )
        XCTAssertEqual(decoded, configured)
        XCTAssertEqual(decoded.setupCommand, "  npm ci  ")

        var blank = configured
        blank.setupCommand = "   "
        XCTAssertNil(blank.effectiveSetupCommand)
    }

    func testWorktreePreparationFingerprintChangesWithDirectoryAndCommand() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let web = root.appendingPathComponent("web")
        try FileManager.default.createDirectory(at: web, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let workspaceID = UUID()
        let first = WorktreePreparation(
            workspaceID: workspaceID,
            worktreePath: root.path,
            workingDirectory: web.path,
            command: "npm ci"
        )
        let same = WorktreePreparation(
            workspaceID: workspaceID,
            worktreePath: root.path,
            workingDirectory: web.path,
            command: " npm ci "
        )
        let changedCommand = WorktreePreparation(
            workspaceID: workspaceID,
            worktreePath: root.path,
            workingDirectory: web.path,
            command: "npm install"
        )

        XCTAssertEqual(first, same)
        XCTAssertEqual(first.scopeID, same.scopeID)
        XCTAssertEqual(first.fingerprint, same.fingerprint)
        XCTAssertNotEqual(first.fingerprint, changedCommand.fingerprint)
        XCTAssertNotEqual(first.scopeID, changedCommand.scopeID)
    }

    func testDecodingFutureSchemaIsRejected() throws {
        let data = try JSONSerialization.data(withJSONObject: [
            "schemaVersion": 2,
            "workspaces": [],
            "preferences": [
                "shellPath": "",
                "logFileSizeMiB": 5,
                "logFileCount": 3,
                "sigintGraceSeconds": 8,
                "sigtermGraceSeconds": 3
            ]
        ])

        XCTAssertThrowsError(try JSONDecoder().decode(AppConfig.self, from: data)) { error in
            XCTAssertEqual(error as? AppConfigDecodingError, .unsupportedSchemaVersion(2))
        }
    }
}
