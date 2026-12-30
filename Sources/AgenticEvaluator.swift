import Foundation

#if canImport(FoundationModels)
import FoundationModels
#endif

public enum AgenticTimeoutError: Error, LocalizedError, Sendable {
    case timedOut(seconds: Double)

    public var errorDescription: String? {
        switch self {
        case .timedOut(let seconds):
            return "Agentic evaluation timed out after \(seconds)s"
        }
    }
}

private final class TimeoutState<T: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var finished = false
    private var continuation: CheckedContinuation<T, Error>?
    private var operationTask: Task<Void, Never>?
    private var timeoutTask: Task<Void, Never>?

    init(continuation: CheckedContinuation<T, Error>) {
        self.continuation = continuation
    }

    func setTasks(operation: Task<Void, Never>, timeout: Task<Void, Never>) {
        lock.lock()
        if finished {
            lock.unlock()
            operation.cancel()
            timeout.cancel()
            return
        }
        self.operationTask = operation
        self.timeoutTask = timeout
        lock.unlock()
    }

    func resume(_ result: Result<T, Error>) {
        lock.lock()
        guard !finished else {
            lock.unlock()
            return
        }
        finished = true
        let cont = continuation
        continuation = nil
        let opTask = operationTask
        let toTask = timeoutTask
        operationTask = nil
        timeoutTask = nil
        lock.unlock()

        opTask?.cancel()
        toTask?.cancel()
        cont?.resume(with: result)
    }
}

/// Runs an async operation with a non-blocking timeout (unlike `withThrowingTaskGroup`, returns immediately on timeout).
public func runWithTimeout<T: Sendable>(
    seconds: Double,
    operation: @escaping @Sendable () async throws -> T
) async throws -> T {
    guard seconds.isFinite, seconds > 0 else {
        throw AgenticTimeoutError.timedOut(seconds: seconds)
    }

    let maxSafeSeconds = Double(UInt64.max / 1_000_000_000)
    let clampedSeconds = min(seconds, maxSafeSeconds)
    let nanoseconds = UInt64(clampedSeconds * 1_000_000_000)

    return try await withCheckedThrowingContinuation { continuation in
        let state = TimeoutState<T>(continuation: continuation)

        let opTask = Task.detached {
            do {
                let value = try await operation()
                state.resume(.success(value))
            } catch {
                state.resume(.failure(error))
            }
        }

        let timeoutTask = Task.detached {
            do {
                try await Task.sleep(nanoseconds: nanoseconds)
                state.resume(.failure(AgenticTimeoutError.timedOut(seconds: seconds)))
            } catch {
                // Cancelled when operation completed first.
            }
        }

        state.setTasks(operation: opTask, timeout: timeoutTask)
    }
}

public actor AgenticEvaluator {
    public static let shared = AgenticEvaluator()

    private init() {}

    /// Apple Foundation Models または セルフチェックにより Agentic Decision を評価する
    public func evaluate(
        command: String,
        mode: AgenticMode,
        timeoutSeconds: Double = GripConfig.defaultAgenticTimeout,
        modelEvaluator: (@Sendable (String, AgenticMode) async throws -> Decision)? = nil
    ) async -> Decision {
        StderrLogger.log("🤖 [Agentic Evaluation] Evaluating command: '\(command)' with mode: \(mode.rawValue)...")

        if let modelEvaluator = modelEvaluator {
            do {
                let decision = try await runWithTimeout(seconds: timeoutSeconds) {
                    try await modelEvaluator(command, mode)
                }
                StderrLogger.log("🤖 [Agentic Evaluation] Response: \(decision.rawValue)")
                return decision
            } catch {
                StderrLogger.log("⚠️ [Agentic Evaluation] Error/timeout during evaluation: \(error.localizedDescription). Falling back to heuristic evaluation.")
                return fallbackEvaluation(command: command, mode: mode)
            }
        }

        #if canImport(FoundationModels)
        if #available(macOS 15.2, *) {
            do {
                let prompt = buildPrompt(command: command, mode: mode)
                let text = try await runWithTimeout(seconds: timeoutSeconds) {
                    let session = LanguageModelSession()
                    let response = try await session.generateResponse(for: prompt)
                    return response.text.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                }

                StderrLogger.log("🤖 [Apple Foundation Model] Response: \(text)")

                if text.contains("allow") || text.contains("yes") || text.contains("safe") {
                    return .allow
                } else if text.contains("deny") || text.contains("no") || text.contains("dangerous") {
                    return .deny
                } else {
                    return .ask
                }
            } catch {
                StderrLogger.log("⚠️ [Apple Foundation Model] Error/timeout during evaluation: \(error.localizedDescription). Falling back to heuristic evaluation.")
            }
        }
        #endif

        // OSの FoundationModels API が利用できない場合のヒューリスティックAIフォールバック評価
        return fallbackEvaluation(command: command, mode: mode)
    }

    private func buildPrompt(command: String, mode: AgenticMode) -> String {
        switch mode {
        case .allowRead:
            return """
            You are a security audit AI engine.
            Analyze the following shell command and determine if it is strictly a read-only (information gathering/status check with no side effects) operation.
            Command: `\(command)`

            Answer strictly with 'ALLOW' if it is read-only. Answer 'ASK' if it performs writes, modifications, or network changes.
            """
        case .allowLowRisk:
            return """
            You are a security audit AI engine.
            Analyze the following shell command and determine if it is low-risk and safe to execute automatically.
            Command: `\(command)`

            Answer strictly with 'ALLOW' if it is low-risk. Answer 'ASK' or 'DENY' if it is high-risk, destructive (e.g. deletion, privilege escalation), or modifies system state.
            """
        }
    }

    /// FoundationModels が利用不可・オフライン等の場合のルールベース/セーフティーフォールバック
    private func fallbackEvaluation(command: String, mode: AgenticMode) -> Decision {
        let lower = command.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()

        switch mode {
        case .allowRead:
            // 読み取り専用コマンドの既知パターン判定
            let readOnlyPrefixes = [
                "ls", "cat", "echo", "pwd", "git status", "git log", "git diff",
                "git show", "git branch", "find", "grep", "rg", "head", "tail",
                "wc", "sw_vers", "whoami", "which", "uname", "env"
            ]
            for prefix in readOnlyPrefixes {
                if lower == prefix || lower.hasPrefix(prefix + " ") || lower.hasPrefix(prefix + "\t") {
                    return .allow
                }
            }
            return .ask

        case .allowLowRisk:
            // 低リスクコマンドの既知パターン
            let highRiskKeywords = ["rm ", "rmdir", "sudo", "chmod", "chown", "dd", "mkfs", "curl", "wget", ">", ">>", "kill", "reboot"]
            for keyword in highRiskKeywords {
                if lower.contains(keyword) {
                    return .ask
                }
            }
            return .allow
        }
    }
}
