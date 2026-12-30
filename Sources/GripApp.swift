import Foundation
import ArgumentParser

public enum OutputFormat: String, ExpressibleByArgument, CaseIterable, Sendable {
    case text
    case json
    case agy
}

@available(macOS 15.0, *)
@main
struct Grip: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "grip",
        abstract: "Advanced Agentic Permission Control CLI Tool for agent command execution.",
        version: "1.0.0"
    )

    @Argument(help: "Command string to evaluate. If omitted, grip reads from stdin.")
    var command: String?

    @Option(name: [.short, .long], help: "Path to custom grip.yaml config file.")
    var config: String?

    @Flag(name: .long, help: "Output decision as JSON format.")
    var json: Bool = false

    @Option(name: .long, help: "Output format: text, json, or agy (auto-detects agy on PreToolUse stdin).")
    var format: OutputFormat?

    @Flag(name: .long, help: "In agy format, emit \"allow\" (pass-through) instead of \"auto_approve\" for allowed commands.")
    var agyPassthroughAllow: Bool = false

    @Flag(name: [.short, .long], help: "Verbose output log (written to stderr).")
    var verbose: Bool = false

    func run() async throws {
        // 1. Parse target command and optional hook metadata
        let stdinPayload: ParsedHookInput?
        let targetCommand: String?

        if let cmd = command, !cmd.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            stdinPayload = nil
            targetCommand = cmd
        } else {
            stdinPayload = HookInput.parseStdinPayload()
            targetCommand = stdinPayload?.command
        }

        // 2. Determine output format
        let effectiveFormat: OutputFormat
        if let explicitFormat = format {
            effectiveFormat = explicitFormat
        } else if stdinPayload?.isAgyPreToolUse == true {
            effectiveFormat = .agy
        } else if json {
            effectiveFormat = .json
        } else {
            effectiveFormat = .text
        }

        // 3. Handle missing command
        guard let commandToEvaluate = targetCommand, !commandToEvaluate.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            if effectiveFormat == .agy {
                let output: AgyHookOutput
                if stdinPayload?.isJSON == true,
                   let toolName = stdinPayload?.toolName,
                   !isShellCommandTool(toolName) {
                    output = AgyHookOutput(
                        rawDecision: "allow",
                        reason: "Non-command tool '\(toolName)' passed through by grip."
                    )
                } else {
                    output = AgyHookOutput(
                        rawDecision: "ask",
                        reason: "No command found in hook payload; prompting for confirmation."
                    )
                }
                emitAgyOutput(output)
                throw ExitCode.success
            }

            StderrLogger.log("Error: No command specified via argument or stdin.\nUsage: grip <command> or pipe JSON/text into grip.")
            throw ExitCode(1)
        }

        // 4. Load Configuration (using payload cwd when present, merging global + workspace unless disabled)
        let gripConfig: GripConfig
        do {
            gripConfig = try GripConfig.load(from: config, workingDirectory: stdinPayload?.cwd)
            if verbose {
                if let cwd = stdinPayload?.cwd {
                    StderrLogger.log("📂 Using workspace search start cwd: \(cwd)")
                }
                StderrLogger.log("📋 Loaded \(gripConfig.rules.count) rules from configuration (default=\(gripConfig.defaultDecision.rawValue), inherit_global=\(gripConfig.inheritGlobal), agentic_timeout=\(gripConfig.agenticTimeout)s).")
                for (idx, r) in gripConfig.rules.enumerated() {
                    StderrLogger.log("   Rule [#\(idx + 1)] name='\(r.name ?? "unnamed")', regex='\(r.regex)', decision=\(String(describing: r.decision)), agentic=\(String(describing: r.agentic))")
                }
            }
        } catch {
            if verbose || effectiveFormat == .agy {
                StderrLogger.log("⚠️ [grip] Failed to parse config file: \(error.localizedDescription). Falling back to defaults.")
            }
            gripConfig = GripConfig(rules: [], defaultDecision: .ask)
        }

        // 5. Evaluate Command
        let evaluator = Evaluator()
        let result = await evaluator.evaluate(command: commandToEvaluate, config: gripConfig)

        // 6. Output Results & Exit Codes
        switch effectiveFormat {
        case .agy:
            let output = AgyHookOutput(
                decision: result.decision,
                reason: result.reason,
                allowAsAutoApprove: !agyPassthroughAllow
            )
            emitAgyOutput(output)
            // Antigravity treats non-zero exit codes from user/workspace PreToolUse hooks as fail-open errors.
            throw ExitCode.success

        case .json:
            let output = HookOutput(decision: result.decision, reason: result.reason, primaryRule: result.primaryRuleName)
            let encoder = JSONEncoder()
            encoder.outputFormatting = .prettyPrinted
            if let data = try? encoder.encode(output), let jsonString = String(data: data, encoding: .utf8) {
                print(jsonString)
            }
            throw exitCode(for: result.decision)

        case .text:
            let symbol: String
            switch result.decision {
            case .allow:    symbol = "✅ ALLOW"
            case .ask:      symbol = "❓ ASK"
            case .forceAsk: symbol = "🛑 FORCE_ASK"
            case .deny:     symbol = "🚫 DENY"
            }
            print("🔒 [grip] Decision: \(symbol)")
            print("   Command: '\(commandToEvaluate)'")
            print("   Reason: \(result.reason)")
            throw exitCode(for: result.decision)
        }
    }

    private func emitAgyOutput(_ output: AgyHookOutput) {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        if let data = try? encoder.encode(output), let jsonString = String(data: data, encoding: .utf8) {
            print(jsonString)
        } else {
            print("{\"decision\":\"ask\",\"reason\":\"Failed to encode hook output.\"}")
        }
    }

    private func exitCode(for decision: Decision) -> ExitCode {
        switch decision {
        case .allow:
            return .success
        case .ask, .forceAsk:
            return ExitCode(1)
        case .deny:
            return ExitCode(2)
        }
    }

    private func isShellCommandTool(_ toolName: String) -> Bool {
        let shellTools: Set<String> = ["run_command", "execute_command", "bash", "shell", "terminal"]
        return shellTools.contains(toolName.lowercased())
    }
}
