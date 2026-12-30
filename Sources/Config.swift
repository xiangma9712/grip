import Foundation
import Yams

public struct Rule: Codable, Sendable {
    public let name: String?
    public let regex: String
    public let exclude: String?
    public let decision: Decision?
    public let agentic: AgenticMode?

    enum CodingKeys: String, CodingKey {
        case name
        case regex
        case exclude
        case decision
        case agentic
        case agenticMode = "agentic_mode"
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.name = try container.decodeIfPresent(String.self, forKey: .name)
        self.regex = try container.decode(String.self, forKey: .regex)
        self.exclude = try container.decodeIfPresent(String.self, forKey: .exclude)
        self.decision = try container.decodeIfPresent(Decision.self, forKey: .decision)

        if let agentic = try container.decodeIfPresent(AgenticMode.self, forKey: .agentic) {
            self.agentic = agentic
        } else if let agenticMode = try container.decodeIfPresent(AgenticMode.self, forKey: .agenticMode) {
            self.agentic = agenticMode
        } else {
            self.agentic = nil
        }
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encodeIfPresent(name, forKey: .name)
        try container.encode(regex, forKey: .regex)
        try container.encodeIfPresent(exclude, forKey: .exclude)
        try container.encodeIfPresent(decision, forKey: .decision)
        try container.encodeIfPresent(agentic, forKey: .agentic)
    }

    public init(name: String? = nil, regex: String, exclude: String? = nil, decision: Decision? = nil, agentic: AgenticMode? = nil) {
        self.name = name
        self.regex = regex
        self.exclude = exclude
        self.decision = decision
        self.agentic = agentic
    }
}

private struct RawGripConfig: Codable {
    let rules: [Rule]?
    let defaultDecision: Decision?
    let inheritGlobal: Bool?
    let agenticTimeout: Double?

    enum CodingKeys: String, CodingKey {
        case rules
        case defaultDecision = "default_decision"
        case inheritGlobal = "inherit_global"
        case agenticTimeout = "agentic_timeout"
    }
}

public struct GripConfig: Codable, Sendable {
    public static let defaultAgenticTimeout: Double = 5.0

    public let rules: [Rule]
    public let defaultDecision: Decision
    public let inheritGlobal: Bool
    public let agenticTimeout: Double

    enum CodingKeys: String, CodingKey {
        case rules
        case defaultDecision = "default_decision"
        case inheritGlobal = "inherit_global"
        case agenticTimeout = "agentic_timeout"
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.rules = try container.decodeIfPresent([Rule].self, forKey: .rules) ?? []
        self.defaultDecision = try container.decodeIfPresent(Decision.self, forKey: .defaultDecision) ?? .ask
        self.inheritGlobal = try container.decodeIfPresent(Bool.self, forKey: .inheritGlobal) ?? true
        let decodedTimeout = try container.decodeIfPresent(Double.self, forKey: .agenticTimeout)
        self.agenticTimeout = Self.sanitizedTimeout(decodedTimeout)
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(rules, forKey: .rules)
        try container.encode(defaultDecision, forKey: .defaultDecision)
        try container.encode(inheritGlobal, forKey: .inheritGlobal)
        try container.encode(agenticTimeout, forKey: .agenticTimeout)
    }

    public init(
        rules: [Rule],
        defaultDecision: Decision = .ask,
        inheritGlobal: Bool = true,
        agenticTimeout: Double = GripConfig.defaultAgenticTimeout
    ) {
        self.rules = rules
        self.defaultDecision = defaultDecision
        self.inheritGlobal = inheritGlobal
        self.agenticTimeout = Self.sanitizedTimeout(agenticTimeout)
    }

    public static func load(
        from customPath: String? = nil,
        workingDirectory: String? = nil,
        globalConfigPath: String? = nil
    ) throws -> GripConfig {
        let fileManager = FileManager.default

        if let path = customPath {
            let url = URL(fileURLWithPath: expandTilde(path, fileManager: fileManager)).standardized
            let raw = try decodeRawConfig(at: url)
            return GripConfig(
                rules: raw.rules ?? [],
                defaultDecision: raw.defaultDecision ?? .ask,
                inheritGlobal: raw.inheritGlobal ?? true,
                agenticTimeout: sanitizedTimeout(raw.agenticTimeout)
            )
        }

        let globalURL: URL
        if let globalConfigPath = globalConfigPath, !globalConfigPath.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            globalURL = URL(fileURLWithPath: expandTilde(globalConfigPath, fileManager: fileManager)).standardized
        } else {
            globalURL = fileManager.homeDirectoryForCurrentUser
                .appendingPathComponent(".config/grip/grip.yaml")
                .standardized
        }

        let startDirPath: String
        if let workingDirectory = workingDirectory, !workingDirectory.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            startDirPath = expandTilde(workingDirectory, fileManager: fileManager)
        } else {
            startDirPath = fileManager.currentDirectoryPath
        }

        let workspaceURL = findWorkspaceConfig(startingAt: URL(fileURLWithPath: startDirPath).standardized, fileManager: fileManager)

        let globalExists = fileManager.fileExists(atPath: globalURL.path)
        let resolvedGlobalPath = globalExists ? globalURL.resolvingSymlinksInPath().standardized.path : nil
        let resolvedWorkspacePath = workspaceURL?.resolvingSymlinksInPath().standardized.path

        // Deduplicate if the discovered workspace config resolves to the same file as the global config.
        let distinctWorkspaceURL: URL?
        if let wsURL = workspaceURL, resolvedWorkspacePath != resolvedGlobalPath {
            distinctWorkspaceURL = wsURL
        } else {
            distinctWorkspaceURL = nil
        }

        let workspaceRaw: RawGripConfig?
        if let wsURL = distinctWorkspaceURL {
            workspaceRaw = try decodeRawConfig(at: wsURL)
        } else {
            workspaceRaw = nil
        }

        let shouldLoadGlobal: Bool
        if let wsRaw = workspaceRaw {
            shouldLoadGlobal = globalExists && (wsRaw.inheritGlobal ?? true)
        } else {
            shouldLoadGlobal = globalExists
        }

        let globalRaw: RawGripConfig?
        if shouldLoadGlobal {
            globalRaw = try decodeRawConfig(at: globalURL)
        } else {
            globalRaw = nil
        }

        if let wsRaw = workspaceRaw, let glRaw = globalRaw {
            return GripConfig(
                rules: (glRaw.rules ?? []) + (wsRaw.rules ?? []),
                defaultDecision: wsRaw.defaultDecision ?? glRaw.defaultDecision ?? .ask,
                inheritGlobal: true,
                agenticTimeout: sanitizedTimeout(wsRaw.agenticTimeout ?? glRaw.agenticTimeout)
            )
        }

        if let wsRaw = workspaceRaw {
            return GripConfig(
                rules: wsRaw.rules ?? [],
                defaultDecision: wsRaw.defaultDecision ?? .ask,
                inheritGlobal: wsRaw.inheritGlobal ?? true,
                agenticTimeout: sanitizedTimeout(wsRaw.agenticTimeout)
            )
        }

        if let glRaw = globalRaw {
            return GripConfig(
                rules: glRaw.rules ?? [],
                defaultDecision: glRaw.defaultDecision ?? .ask,
                inheritGlobal: glRaw.inheritGlobal ?? true,
                agenticTimeout: sanitizedTimeout(glRaw.agenticTimeout)
            )
        }

        return GripConfig(rules: [], defaultDecision: .ask)
    }

    private static func findWorkspaceConfig(startingAt startDir: URL, fileManager: FileManager) -> URL? {
        var currentDir = startDir
        let maxDepth = 20
        var depth = 0

        while depth < maxDepth {
            let candidate = currentDir.appendingPathComponent(".agents/grip.yaml")
            if fileManager.fileExists(atPath: candidate.path) {
                return candidate
            }

            let candidateDirect = currentDir.appendingPathComponent("grip.yaml")
            if fileManager.fileExists(atPath: candidateDirect.path) {
                return candidateDirect
            }

            let parentDir = currentDir.deletingLastPathComponent().standardized
            if parentDir.path == currentDir.path {
                break
            }
            currentDir = parentDir
            depth += 1
        }

        return nil
    }

    private static func decodeRawConfig(at url: URL) throws -> RawGripConfig {
        let data = try Data(contentsOf: url)
        let yamlString = String(data: data, encoding: .utf8) ?? ""
        let decoder = YAMLDecoder()
        return try decoder.decode(RawGripConfig.self, from: yamlString)
    }

    private static func sanitizedTimeout(_ value: Double?) -> Double {
        guard let value = value, value.isFinite, value > 0 else {
            return defaultAgenticTimeout
        }
        return value
    }

    private static func expandTilde(_ path: String, fileManager: FileManager) -> String {
        let home = fileManager.homeDirectoryForCurrentUser.path
        if path == "~" {
            return home
        }
        if path.hasPrefix("~/") {
            return home + String(path.dropFirst(1))
        }
        return path
    }
}
