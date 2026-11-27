import Foundation

/// 受支持的 CLI 类型。持久化时使用 rawValue，不使用界面显示名。
public enum CLIKind: String, Codable, CaseIterable, Sendable {
    case claudeCode = "claude-code"
    case codex
    case grok

    public var displayName: String {
        switch self {
        case .claudeCode: "Claude Code"
        case .codex: "Codex"
        case .grok: "Grok"
        }
    }

    /// 该 CLI 的默认命令名，新建配置时作为启动器的初始值。
    public var defaultCommand: String {
        switch self {
        case .claudeCode: "claude"
        case .codex: "codex"
        case .grok: "grok"
        }
    }
}

/// 一份启动配置。只有已确认的三个字段：配置名称、CLI 类型、启动器。
/// `id` 在创建时生成，编辑不改变，复制产生新 ID。
public struct LaunchProfile: Codable, Equatable, Hashable, Sendable, Identifiable {
    public let id: UUID
    public var name: String
    public var cli: CLIKind
    /// 用户填写的启动入口原文（命令名或绝对路径），TermHarbor 不替换、不追加参数。必须填写。
    public var entry: String

    public init(id: UUID, name: String, cli: CLIKind, entry: String) {
        self.id = id
        self.name = name
        self.cli = cli
        self.entry = entry
    }

    private enum CodingKeys: String, CodingKey { case id, name, cli, entry }

    /// 旧版本允许启动器留空（表示执行该 CLI 的默认命令）；读回时补成默认命令名，行为不变。
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(UUID.self, forKey: .id)
        name = try c.decode(String.self, forKey: .name)
        cli = try c.decode(CLIKind.self, forKey: .cli)
        let stored = try c.decode(String.self, forKey: .entry)
        entry = stored.isEmpty ? cli.defaultCommand : stored
    }
}

/// 新增或编辑配置时的表单输入。
public struct ProfileDraft: Equatable, Sendable {
    public static let maxNameLength = 80
    public static let maxEntryLength = 1024

    /// 复制配置的默认名称：原名 + “ 副本”，截短原名使结果不超过名称长度上限（界面与核心共用）。
    public static func copyName(of name: String, suffix: String = " Copy") -> String {
        return String(name.prefix(maxNameLength - suffix.count)) + suffix
    }

    public var name: String
    public var cli: CLIKind
    public var entry: String

    public init(name: String, cli: CLIKind, entry: String) {
        self.name = name
        self.cli = cli
        self.entry = entry
    }

    /// 去除首尾空白并校验。启动器必须填写（命令名或路径）；这里只做格式校验，是否存在、可执行在启动时检查。
    public func validated() throws -> ProfileDraft {
        let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let entry = entry.trimmingCharacters(in: .whitespacesAndNewlines)
        if name.isEmpty { throw ProfileError.invalidName("Profile name cannot be empty") }
        if name.count > Self.maxNameLength {
            throw ProfileError.invalidName("Profile name cannot exceed \(Self.maxNameLength) characters")
        }
        if name.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }) {
            throw ProfileError.invalidName("Profile name cannot contain control characters")
        }
        if entry.isEmpty { throw ProfileError.invalidEntry("Launcher cannot be empty") }
        if entry.count > Self.maxEntryLength {
            throw ProfileError.invalidEntry("Launcher path is too long")
        }
        if entry.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }) {
            throw ProfileError.invalidEntry("Launcher cannot contain line breaks or control characters")
        }
        return ProfileDraft(name: name, cli: cli, entry: entry)
    }
}

public enum ProfileError: Error, Equatable, LocalizedError {
    case invalidName(String)
    case invalidEntry(String)
    case notFound(UUID)
    case corruptStore(String)
    case unsupportedSchema(Int)

    public var errorDescription: String? {
        switch self {
        case .invalidName(let reason), .invalidEntry(let reason): reason
        case .notFound: "Profile does not exist or was deleted"
        case .corruptStore(let detail): "Cannot read the profile file: \(detail)"
        case .unsupportedSchema(let version): "Profile file version \(version) is not supported"
        }
    }
}
