import Foundation

public struct ParsedHookInput: Sendable, Equatable {
    public let command: String?
    public let cwd: String?
    public let hookEventName: String?
    public let toolName: String?
    public let isAgyPreToolUse: Bool
    public let isJSON: Bool

    public init(
        command: String?,
        cwd: String? = nil,
        hookEventName: String? = nil,
        toolName: String? = nil,
        isAgyPreToolUse: Bool = false,
        isJSON: Bool = false
    ) {
        self.command = command
        self.cwd = cwd
        self.hookEventName = hookEventName
        self.toolName = toolName
        self.isAgyPreToolUse = isAgyPreToolUse
        self.isJSON = isJSON
    }
}

public struct HookInput: Codable, Sendable {
    public let command: String?
    public let tool: String?
    public let toolName: String?
    public let args: [String]?
    public let input: [String: String]?

    enum CodingKeys: String, CodingKey {
        case command
        case tool
        case toolName = "tool_name"
        case args
        case input
    }

    public static func parse(data: Data) -> ParsedHookInput? {
        guard !data.isEmpty else {
            return nil
        }

        // Parse via JSONSerialization so mixed-type JSON objects (e.g. WaitMsBeforeAsync: 5000, IsDaemon: false, timeout: 120000) never fail decoding.
        if let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] {
            let hookEventName = nonEmptyString(json["hookEventName"])
            let isAgyPreToolUse = (hookEventName == "PreToolUse")

            let toolCall = json["toolCall"] as? [String: Any]
            let toolCallArgs = toolCall?["args"] as? [String: Any]
            let toolInput = json["tool_input"] as? [String: Any]
            let legacyInput = json["input"] as? [String: Any]

            let toolName = firstNonEmpty(
                toolCall?["name"],
                json["tool_name"],
                json["tool"]
            )

            // Do NOT fall back to toolCall.args.Cwd to prevent an agent from escaping workspace .agents/grip.yaml.
            let workspacePaths = json["workspacePaths"] as? [String]
            let cwd = firstNonEmpty(
                json["cwd"],
                workspacePaths?.first
            )

            let argsCommand: String?
            if let args = json["args"] as? [String], !args.isEmpty {
                argsCommand = nonEmptyString(args.joined(separator: " "))
            } else {
                argsCommand = nil
            }

            let command = firstNonEmpty(
                toolCallArgs?["CommandLine"],
                toolCallArgs?["commandLine"],
                toolCallArgs?["command"],
                toolCallArgs?["cmd"],
                toolInput?["command"],
                toolInput?["cmd"],
                json["command"],
                legacyInput?["command"],
                argsCommand
            )

            return ParsedHookInput(
                command: command,
                cwd: cwd,
                hookEventName: hookEventName,
                toolName: toolName,
                isAgyPreToolUse: isAgyPreToolUse,
                isJSON: true
            )
        }

        // Fallback to plain text command input
        if let text = String(data: data, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines),
           !text.isEmpty {
            return ParsedHookInput(
                command: text,
                cwd: nil,
                hookEventName: nil,
                toolName: nil,
                isAgyPreToolUse: false,
                isJSON: false
            )
        }

        return nil
    }

    public static func parseStdinPayload() -> ParsedHookInput? {
        let fileHandle = FileHandle.standardInput
        guard let data = try? fileHandle.readToEnd(), !data.isEmpty else {
            return nil
        }
        return parse(data: data)
    }

    public static func parseStdin() -> String? {
        return parseStdinPayload()?.command
    }

    private static func nonEmptyString(_ value: Any?) -> String? {
        guard let str = value as? String else { return nil }
        let trimmed = str.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    private static func firstNonEmpty(_ values: Any?...) -> String? {
        for value in values {
            if let str = nonEmptyString(value) {
                return str
            }
        }
        return nil
    }
}

/// Strict protojson-compatible output payload for Antigravity PreToolUse hooks.
/// Contains ONLY `decision` and `reason` keys.
public struct AgyHookOutput: Codable, Sendable, Equatable {
    public let decision: String
    public let reason: String

    public init(decision: Decision, reason: String, allowAsAutoApprove: Bool = true) {
        switch decision {
        case .allow:
            self.decision = allowAsAutoApprove ? "auto_approve" : "allow"
        case .ask:
            self.decision = "ask"
        case .forceAsk:
            self.decision = "force_ask"
        case .deny:
            self.decision = "deny"
        }
        self.reason = reason
    }

    public init(rawDecision: String, reason: String) {
        self.decision = rawDecision
        self.reason = reason
    }
}

public struct HookOutput: Codable, Sendable {
    public let decision: String
    public let allowed: Bool
    public let reason: String
    public let primaryRule: String?
    public let message: String

    public init(decision: Decision, reason: String, primaryRule: String?, message: String? = nil) {
        self.decision = decision.rawValue
        self.allowed = (decision == .allow)
        self.reason = reason
        self.primaryRule = primaryRule

        if let customMsg = message {
            self.message = customMsg
        } else {
            switch decision {
            case .allow:
                self.message = "✅ Command execution allowed by grip permission control."
            case .ask:
                self.message = "❓ Command requires user confirmation: \(reason)"
            case .forceAsk:
                self.message = "🛑 Command requires explicit user confirmation (force_ask): \(reason)"
            case .deny:
                self.message = "🚫 Command execution blocked by grip security policy: \(reason)"
            }
        }
    }
}
