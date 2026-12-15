import CryptoKit
import Darwin
import Foundation

public struct WorktreeServiceOverride: Codable, Equatable, Sendable {
    public var ports: [Int]
    public var command: String?
    public var relativeDirectory: String?
    public var environment: [EnvironmentEntry]
    public var healthCheck: HealthCheckConfig
    public var portEnvironmentVariable: String?
    public var setupCommand: String?

    public init(ports: [Int], command: String?, relativeDirectory: String?,
                environment: [EnvironmentEntry], healthCheck: HealthCheckConfig, portEnvironmentVariable: String? = nil,
                setupCommand: String? = nil) {
        self.ports = ports
        self.command = command
        self.relativeDirectory = relativeDirectory
        self.environment = environment
        self.healthCheck = healthCheck
        self.portEnvironmentVariable = portEnvironmentVariable
        self.setupCommand = setupCommand
    }

    public var effectiveSetupCommand: String? {
        let value = setupCommand?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return value.isEmpty ? nil : value
    }
}

public struct WorktreePreparation: Equatable, Sendable {
    public let workspaceID: UUID
    public let worktreePath: String
    public let command: String
    public let fingerprint: String
    public let scopeID: UUID

    public init(workspaceID: UUID, worktreePath: String, workingDirectory: String, command: String) {
        let normalizedCommand = command.trimmingCharacters(in: .whitespacesAndNewlines)
        let canonicalWorktreePath = WorktreeTarget.canonical(worktreePath)
        let canonicalDirectory = URL(fileURLWithPath: workingDirectory, isDirectory: true)
            .resolvingSymlinksInPath()
            .standardizedFileURL
            .path
        self.workspaceID = workspaceID
        self.worktreePath = canonicalWorktreePath
        self.command = normalizedCommand
        fingerprint = Self.digest(
            "\(canonicalDirectory)\u{0}\(Self.directoryIdentity(canonicalDirectory))\u{0}\(normalizedCommand)"
        )
        scopeID = Self.stableUUID(
            "\(workspaceID.uuidString)\u{0}\(canonicalWorktreePath)\u{0}\(canonicalDirectory)\u{0}\(normalizedCommand)"
        )
    }

    private static func digest(_ value: String) -> String {
        SHA256.hash(data: Data(value.utf8))
            .map { String(format: "%02x", $0) }
            .joined()
    }

    private static func stableUUID(_ value: String) -> UUID {
        var bytes = Array(SHA256.hash(data: Data(value.utf8)).prefix(16))
        bytes[6] = (bytes[6] & 0x0f) | 0x80
        bytes[8] = (bytes[8] & 0x3f) | 0x80
        return UUID(uuid: (bytes[0], bytes[1], bytes[2], bytes[3], bytes[4], bytes[5], bytes[6], bytes[7],
                           bytes[8], bytes[9], bytes[10], bytes[11], bytes[12], bytes[13], bytes[14], bytes[15]))
    }

    private static func directoryIdentity(_ path: String) -> String {
        var info = stat()
        guard lstat(path, &info) == 0 else { return "missing" }
        return "\(info.st_dev):\(info.st_ino)"
    }
}

public enum WorktreeError: LocalizedError {
    case invalid(String)

    public var errorDescription: String? {
        switch self { case let .invalid(message): message }
    }
}

public struct WorktreeTarget: Identifiable, Codable, Equatable, Sendable {
    public let path: String
    public let label: String
    public let available: Bool
    public let isDefault: Bool
    public var checkoutRoot: String? = nil
    public var id: String { path }

    public static func unavailable(path: String) -> Self {
        Self(path: path, label: URL(fileURLWithPath: path).lastPathComponent, available: false, isDefault: false)
    }

    public static func canonical(_ path: String) -> String {
        URL(fileURLWithPath: path, isDirectory: true).resolvingSymlinksInPath().standardizedFileURL.path
    }

    public static func discover(_ workspace: WorkspaceConfig) async -> [Self] {
        await discoverSnapshot(workspace).targets
    }

    public static func discoverSnapshot(_ workspace: WorkspaceConfig) async -> WorktreeDiscoverySnapshot {
        await Task.detached(priority: .userInitiated) {
            let base = canonical(workspace.rootDirectory)
            var targets = [Self(path: base, label: "默认目录", available: directoryExists(base), isDefault: true)]
            var currentLinkedPaths: Set<String>?
            if let result = git(["rev-parse", "--show-prefix"], at: base),
               let listing = git(["worktree", "list", "--porcelain", "-z"], at: base) {
                currentLinkedPaths = []
                let prefix = result.hasSuffix("\n") ? String(result.dropLast()) : result
                for record in listing.components(separatedBy: "\0\0") {
                    let fields = record.split(separator: "\0")
                    guard let first = fields.first, first.hasPrefix("worktree "),
                          !fields.contains("bare") else { continue }
                    let checkout = String(first.dropFirst("worktree ".count))
                    let checkoutRoot = canonical(checkout)
                    let path = canonical(URL(fileURLWithPath: checkout).appendingPathComponent(prefix).path)
                    guard path == checkoutRoot || path.hasPrefix(checkoutRoot + "/") else { continue }
                    currentLinkedPaths?.insert(path)
                    let branch = fields.first { $0.hasPrefix("branch refs/heads/") }
                    let head = fields.first { $0.hasPrefix("HEAD ") }
                    let label = branch.map { String($0.dropFirst("branch refs/heads/".count)) }
                        ?? head.map { String($0.dropFirst(5).prefix(8)) } ?? "Worktree"
                    let available = directoryExists(path) && !fields.contains { $0.hasPrefix("prunable") }
                    if path == base {
                        targets[0] = Self(path: path, label: "默认目录 · " + label, available: available, isDefault: true, checkoutRoot: checkoutRoot)
                    } else if !targets.contains(where: { $0.path == path }) {
                        targets.append(Self(path: path, label: label, available: available, isDefault: false, checkoutRoot: checkoutRoot))
                    }
                }
            }
            let missing = (workspace.worktreeOverrides ?? [:]).keys.sorted()
                .filter { path in !targets.contains { $0.path == path } }
            targets += missing.map(Self.unavailable)
            return WorktreeDiscoverySnapshot(targets: targets, currentLinkedPaths: currentLinkedPaths)
        }.value
    }

    public static func matching(directory: String, in workspace: WorkspaceConfig) async -> Self? {
        let directory = canonical(directory)
        guard directoryExists(directory) else { return nil }
        let root = await Task.detached {
            git(["rev-parse", "--show-toplevel"], at: directory)
                .map { $0.hasSuffix("\n") ? String($0.dropLast()) : $0 }
                .map(canonical)
        }.value
        let targets = await discover(workspace)
        if let root {
            return targets.first { $0.available && $0.checkoutRoot == root }
        }
        return targets.first {
            $0.isDefault && $0.available && $0.checkoutRoot == nil &&
                (directory == $0.path || directory.hasPrefix($0.path + "/"))
        }
    }

    private static func git(_ arguments: [String], at path: String) -> String? {
        let process = Process()
        let output = Pipe()
        let commandLineToolsGit = "/Library/Developer/CommandLineTools/usr/bin/git"
        let executable = FileManager.default.isExecutableFile(atPath: commandLineToolsGit) ? commandLineToolsGit : "/usr/bin/git"
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = ["-C", path] + arguments
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        var environment = ProcessInfo.processInfo.environment
        for key in environment.keys.filter({ $0.hasPrefix("GIT_") }) { environment[key] = nil }
        process.environment = environment
        do { try process.run() } catch { return nil }
        let bytes = output.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return process.terminationStatus == 0 ? String(data: bytes, encoding: .utf8) : nil
    }

    static func directoryExists(_ path: String) -> Bool {
        var isDirectory: ObjCBool = false
        return FileManager.default.fileExists(atPath: path, isDirectory: &isDirectory) && isDirectory.boolValue
    }

    public static func instanceID(workspaceID: UUID, serviceID: UUID, path: String) -> UUID {
        let key = Data("\(workspaceID)/\(serviceID)/\(path)".utf8)
        var bytes = Array(SHA256.hash(data: key).prefix(16))
        bytes[6] = (bytes[6] & 0x0f) | 0x80
        bytes[8] = (bytes[8] & 0x3f) | 0x80
        return UUID(uuid: (bytes[0], bytes[1], bytes[2], bytes[3], bytes[4], bytes[5], bytes[6], bytes[7],
                           bytes[8], bytes[9], bytes[10], bytes[11], bytes[12], bytes[13], bytes[14], bytes[15]))
    }

    public static func localPort(_ health: HealthCheckConfig) -> Int? {
        let endpoint: (host: String, port: Int)
        switch health {
        case .none: return nil
        case let .http(url):
            guard let host = url.host else { return nil }
            endpoint = (host, url.port ?? (url.scheme?.lowercased() == "https" ? 443 : 80))
        case let .tcp(host, port):
            endpoint = (host, port)
        }

        let host = endpoint.host.trimmingCharacters(in: CharacterSet(charactersIn: "[]"))
        let interfaces = Set(interfaceAddresses().compactMap(numericHost))
        let resolved = addresses(host: host, port: nil).compactMap(numericHost)
        return resolved.contains { value in
            let address = value.hasPrefix("::ffff:") ? String(value.dropFirst("::ffff:".count)) : value
            return address.hasPrefix("127.") ||
                address == "::1" || address == "::" || address == "0.0.0.0" || interfaces.contains(address)
        } ? endpoint.port : nil
    }

    static func portIsFree(_ port: Int) -> Bool {
        let wildcard = addresses(host: nil, port: port)
        guard !wildcard.isEmpty else { return false }
        // Darwin can bind a wildcard with SO_REUSEADDR while a specific address is
        // listening. Probe both the wildcard and the addresses currently on the Mac.
        return (wildcard + interfaceAddresses()).allSatisfy { address in
            address.withUnsafeBytes { bytes in
                var storage = sockaddr_storage()
                withUnsafeMutableBytes(of: &storage) { $0.copyBytes(from: bytes) }
                let family = Int32(storage.ss_family)
                let descriptor = Darwin.socket(family, SOCK_STREAM, IPPROTO_TCP)
                guard descriptor >= 0 else { return errno == EAFNOSUPPORT || errno == EPROTONOSUPPORT }
                defer { Darwin.close(descriptor) }

                var enabled: Int32 = 1
                let optionLength = socklen_t(MemoryLayout<Int32>.size)
                guard setsockopt(descriptor, SOL_SOCKET, SO_REUSEADDR, &enabled, optionLength) == 0 else { return false }
                if family == AF_INET6,
                   setsockopt(descriptor, IPPROTO_IPV6, IPV6_V6ONLY, &enabled, optionLength) != 0 { return false }

                return withUnsafeMutablePointer(to: &storage) { pointer in
                    if family == AF_INET {
                        pointer.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { $0.pointee.sin_port = UInt16(port).bigEndian }
                    } else {
                        pointer.withMemoryRebound(to: sockaddr_in6.self, capacity: 1) { $0.pointee.sin6_port = UInt16(port).bigEndian }
                    }
                    return pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                        if Darwin.bind(descriptor, $0, socklen_t(bytes.count)) != 0 {
                            return errno == EADDRNOTAVAIL
                        }
                        return Darwin.listen(descriptor, 1) == 0
                    }
                }
            }
        }
    }

    private static func interfaceAddresses() -> [Data] {
        var first: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&first) == 0, let first else { return [] }
        defer { freeifaddrs(first) }
        var result: [Data] = []
        var current: UnsafeMutablePointer<ifaddrs>? = first
        while let entry = current {
            if let address = entry.pointee.ifa_addr,
               [AF_INET, AF_INET6].contains(Int32(address.pointee.sa_family)) {
                result.append(Data(bytes: address, count: Int(address.pointee.sa_len)))
            }
            current = entry.pointee.ifa_next
        }
        return result
    }

    private static func addresses(host: String?, port: Int?) -> [Data] {
        var hints = addrinfo()
        hints.ai_flags = host == nil ? AI_PASSIVE : 0
        hints.ai_socktype = SOCK_STREAM
        var first: UnsafeMutablePointer<addrinfo>?
        let service = port.map(String.init)
        let status = (host ?? "").withCString { name in
            (service ?? "").withCString { number in
                getaddrinfo(host == nil ? nil : name, service == nil ? nil : number, &hints, &first)
            }
        }
        guard status == 0, let first else { return [] }
        defer { freeaddrinfo(first) }
        var result: [Data] = []
        var current: UnsafeMutablePointer<addrinfo>? = first
        while let entry = current {
            if let address = entry.pointee.ai_addr, [AF_INET, AF_INET6].contains(entry.pointee.ai_family) {
                result.append(Data(bytes: address, count: Int(entry.pointee.ai_addrlen)))
            }
            current = entry.pointee.ai_next
        }
        return result
    }

    private static func numericHost(_ address: Data) -> String? {
        var aligned = sockaddr_storage()
        withUnsafeMutableBytes(of: &aligned) { $0.copyBytes(from: address) }
        var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
        let status = withUnsafePointer(to: &aligned) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                getnameinfo($0, socklen_t(address.count), &host, socklen_t(host.count), nil, 0, NI_NUMERICHOST)
            }
        }
        guard status == 0 else { return nil }
        let length = host.firstIndex(of: 0) ?? host.count
        return String(decoding: host.prefix(length).map(UInt8.init(bitPattern:)), as: UTF8.self)
    }
}

public struct WorktreeDiscoverySnapshot: Equatable, Sendable {
    public let targets: [WorktreeTarget]
    /// `nil` means Git could not provide an authoritative worktree listing.
    public let currentLinkedPaths: Set<String>?

    public init(targets: [WorktreeTarget], currentLinkedPaths: Set<String>?) {
        self.targets = targets
        self.currentLinkedPaths = currentLinkedPaths
    }
}
