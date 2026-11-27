import Foundation

/// 启动配置的本地持久化。
///
/// 文件为 JSON（`schemaVersion` + `profiles`），每次修改都先读取、再整体原子替换，
/// 文件权限 0600、目录 0700。旧版本遗留的多余字段（目录、策略等）在读取时被忽略，
/// 下次保存时自然丢弃。文件损坏时报错，不会用空列表覆盖。
public final class ProfileStore: @unchecked Sendable {
    public static let schemaVersion = 1

    public let fileURL: URL
    private let lock = NSLock()
    private let makeID: @Sendable () -> UUID

    public init(fileURL: URL, makeID: @escaping @Sendable () -> UUID = { UUID() }) {
        self.fileURL = fileURL
        self.makeID = makeID
    }

    /// 默认位置：~/Library/Application Support/TermHarbor/profiles.json
    public static func defaultFileURL() -> URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        return base.appendingPathComponent("TermHarbor", isDirectory: true)
            .appendingPathComponent("profiles.json")
    }

    public func all() throws -> [LaunchProfile] {
        try locked { try load() }
    }

    public func profile(id: UUID) throws -> LaunchProfile? {
        try all().first { $0.id == id }
    }

    @discardableResult
    public func create(_ draft: ProfileDraft) throws -> LaunchProfile {
        let value = try draft.validated()
        return try locked {
            var list = try load()
            let profile = LaunchProfile(id: makeID(), name: value.name, cli: value.cli, entry: value.entry)
            list.append(profile)
            try save(list)
            return profile
        }
    }

    @discardableResult
    public func update(id: UUID, with draft: ProfileDraft) throws -> LaunchProfile {
        let value = try draft.validated()
        return try locked {
            var list = try load()
            guard let index = list.firstIndex(where: { $0.id == id }) else { throw ProfileError.notFound(id) }
            list[index] = LaunchProfile(id: id, name: value.name, cli: value.cli, entry: value.entry)
            try save(list)
            return list[index]
        }
    }

    /// 复制配置：内容相同，ID 全新。未指定名称时追加“ 副本”。
    @discardableResult
    public func duplicate(id: UUID, name: String? = nil) throws -> LaunchProfile {
        try locked {
            var list = try load()
            guard let source = list.first(where: { $0.id == id }) else { throw ProfileError.notFound(id) }
            let value = try ProfileDraft(name: name ?? ProfileDraft.copyName(of: source.name), cli: source.cli, entry: source.entry).validated()
            let copy = LaunchProfile(id: makeID(), name: value.name, cli: value.cli, entry: value.entry)
            list.append(copy)
            try save(list)
            return copy
        }
    }

    public func delete(id: UUID) throws {
        try locked {
            var list = try load()
            guard list.contains(where: { $0.id == id }) else { throw ProfileError.notFound(id) }
            list.removeAll { $0.id == id }
            try save(list)
        }
    }

    // MARK: - 文件读写

    private struct FileFormat: Codable {
        var schemaVersion: Int
        var profiles: [LaunchProfile]
    }

    private func locked<T>(_ body: () throws -> T) rethrows -> T {
        lock.lock()
        defer { lock.unlock() }
        return try body()
    }

    private func load() throws -> [LaunchProfile] {
        let data: Data
        do {
            data = try Data(contentsOf: fileURL)
        } catch CocoaError.fileReadNoSuchFile {
            return []
        } catch {
            throw ProfileError.corruptStore(error.localizedDescription)
        }
        let file: FileFormat
        do {
            file = try JSONDecoder().decode(FileFormat.self, from: data)
        } catch {
            throw ProfileError.corruptStore("Invalid JSON")
        }
        guard file.schemaVersion == Self.schemaVersion else {
            throw ProfileError.unsupportedSchema(file.schemaVersion)
        }
        if Set(file.profiles.map(\.id)).count != file.profiles.count {
            throw ProfileError.corruptStore("Duplicate profile ID")
        }
        return file.profiles
    }

    private func save(_ profiles: [LaunchProfile]) throws {
        let fm = FileManager.default
        let directory = fileURL.deletingLastPathComponent()
        try fm.createDirectory(at: directory, withIntermediateDirectories: true,
                               attributes: [.posixPermissions: 0o700])
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        let data = try encoder.encode(FileFormat(schemaVersion: Self.schemaVersion, profiles: profiles))
        try data.write(to: fileURL, options: [.atomic])
        try fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: fileURL.path)
    }
}
