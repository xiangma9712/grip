import Foundation

public struct EvaluationResult: Sendable {
    public let decision: Decision
    public let matchedRules: [Rule]
    public let primaryRuleName: String?
    public let isDeterministic: Bool
    public let reason: String
}

public struct Evaluator: Sendable {
    public init() {}

    public func evaluate(command: String, config: GripConfig) async -> EvaluationResult {
        let splitResult = ShellCommandSplitter.split(command)

        // Malformed shell syntax (e.g. unclosed quotes/subshells): escalate to at least .ask so it can never auto-allow.
        if splitResult.hasParseError {
            let rawResult = await evaluateSingle(command: command, config: config)
            let escalated = Decision.mostRestrictive(rawResult.decision, .ask)
            if escalated != rawResult.decision {
                return EvaluationResult(
                    decision: escalated,
                    matchedRules: rawResult.matchedRules,
                    primaryRuleName: rawResult.primaryRuleName,
                    isDeterministic: rawResult.isDeterministic,
                    reason: "Malformed shell syntax (e.g. unclosed quote or substitution) detected; escalated to \(escalated.rawValue)."
                )
            }
            return rawResult
        }

        if !splitResult.isCompound || splitResult.segments.isEmpty {
            return await evaluateSingle(command: splitResult.segments.first ?? command, config: config)
        }

        // Compound command: evaluate restrictive (> allow) deterministic rules against the full raw command first
        // so cross-segment security rules like `curl .* | sh` remain effective without allowing `^gh pr view` to bypass.
        var overallDecision: Decision = .allow
        var winningRuleName: String? = nil
        var winningIsDeterministic = true
        var winningReason = ""
        var allMatchedRules: [Rule] = []

        if let fullRestrictive = evaluateRestrictiveDeterministicRules(command: command, config: config) {
            overallDecision = fullRestrictive.decision
            winningRuleName = fullRestrictive.rule.name ?? "Unnamed Rule"
            winningIsDeterministic = true
            winningReason = "Matched deterministic rule '\(winningRuleName ?? "Unnamed Rule")' on full command -> \(overallDecision.rawValue)"
            allMatchedRules.append(contentsOf: fullRestrictive.matchedRules)

            if overallDecision == .deny {
                return EvaluationResult(
                    decision: .deny,
                    matchedRules: allMatchedRules,
                    primaryRuleName: winningRuleName,
                    isDeterministic: true,
                    reason: winningReason
                )
            }
        }

        var hasWinner = (winningRuleName != nil)

        for segment in splitResult.segments {
            let segResult = await evaluateSingle(command: segment, config: config)
            allMatchedRules.append(contentsOf: segResult.matchedRules)

            let shouldReplace: Bool
            if !hasWinner {
                shouldReplace = true
            } else if segResult.decision > overallDecision {
                shouldReplace = true
            } else if segResult.decision == overallDecision && segResult.isDeterministic && !winningIsDeterministic {
                shouldReplace = true
            } else {
                shouldReplace = false
            }

            if shouldReplace {
                hasWinner = true
                overallDecision = segResult.decision
                winningRuleName = segResult.primaryRuleName
                winningIsDeterministic = segResult.isDeterministic
                winningReason = "Segment '\(segment)': \(segResult.reason)"
            }

            if overallDecision == .deny {
                break
            }
        }

        let finalReason: String
        if overallDecision == .allow {
            finalReason = "All \(splitResult.segments.count) command segments allowed -> allow"
        } else {
            finalReason = winningReason
        }

        return EvaluationResult(
            decision: overallDecision,
            matchedRules: allMatchedRules,
            primaryRuleName: winningRuleName,
            isDeterministic: winningIsDeterministic,
            reason: finalReason
        )
    }

    private func evaluateRestrictiveDeterministicRules(
        command: String,
        config: GripConfig
    ) -> (decision: Decision, rule: Rule, matchedRules: [Rule])? {
        let matched = matchRules(command: command, config: config)
        let deterministicRules = matched.filter { $0.decision != nil }
        guard !deterministicRules.isEmpty else { return nil }

        var strictestDecision: Decision = .allow
        var winningRule: Rule? = nil

        for rule in deterministicRules {
            guard let dec = rule.decision else { continue }
            if winningRule == nil || dec > strictestDecision {
                strictestDecision = dec
                winningRule = rule
            }
        }

        guard let rule = winningRule, strictestDecision > .allow else {
            return nil
        }

        return (strictestDecision, rule, matched)
    }

    private func evaluateSingle(command: String, config: GripConfig) async -> EvaluationResult {
        // 1. コマンドにマッチする全ルールを抽出
        let matchedRules = matchRules(command: command, config: config)

        if matchedRules.isEmpty {
            return EvaluationResult(
                decision: config.defaultDecision,
                matchedRules: [],
                primaryRuleName: nil,
                isDeterministic: true,
                reason: "No rules matched. Used default decision: \(config.defaultDecision.rawValue)"
            )
        }

        // 2. マッチしたルールを deterministic と agentic に分別
        let deterministicMatchedRules = matchedRules.filter { $0.decision != nil }
        let agenticMatchedRules = matchedRules.filter { $0.agentic != nil }

        // 3. deterministic にも agentic にも match する場合は deterministic 優先
        if !deterministicMatchedRules.isEmpty {
            // 複数の deterministic rule が match する場合はより厳しいもの（deny 優先）
            // strictness order: allow < ask < force_ask < deny
            var strictnessDecision: Decision = .allow
            var winningRule: Rule? = nil

            for rule in deterministicMatchedRules {
                guard let dec = rule.decision else { continue }
                if winningRule == nil || dec > strictnessDecision {
                    strictnessDecision = dec
                    winningRule = rule
                }
            }

            let ruleName = winningRule?.name ?? "Unnamed Rule"
            return EvaluationResult(
                decision: strictnessDecision,
                matchedRules: matchedRules,
                primaryRuleName: ruleName,
                isDeterministic: true,
                reason: "Matched deterministic rule '\(ruleName)' -> \(strictnessDecision.rawValue)"
            )
        }

        // 4. deterministic がなく、agentic のみにマッチした場合
        if !agenticMatchedRules.isEmpty {
            var finalDecision: Decision = .allow
            var evaluatedModes: [String] = []

            for rule in agenticMatchedRules {
                guard let mode = rule.agentic else { continue }
                let result = await AgenticEvaluator.shared.evaluate(
                    command: command,
                    mode: mode,
                    timeoutSeconds: config.agenticTimeout
                )
                evaluatedModes.append("\(rule.name ?? "Rule")(\(mode.rawValue)->\(result.rawValue))")

                // より厳しい方を採用
                finalDecision = Decision.mostRestrictive(finalDecision, result)
            }

            let ruleName = agenticMatchedRules.first?.name ?? "Agentic Rule"
            return EvaluationResult(
                decision: finalDecision,
                matchedRules: matchedRules,
                primaryRuleName: ruleName,
                isDeterministic: false,
                reason: "Evaluated agentic rules [\(evaluatedModes.joined(separator: ", "))] -> \(finalDecision.rawValue)"
            )
        }

        return EvaluationResult(
            decision: config.defaultDecision,
            matchedRules: matchedRules,
            primaryRuleName: nil,
            isDeterministic: true,
            reason: "Matched rules had no actionable decision. Used default decision."
        )
    }

    private func matchRules(command: String, config: GripConfig) -> [Rule] {
        var matchedRules: [Rule] = []
        let range = NSRange(location: 0, length: command.utf16.count)

        for rule in config.rules {
            // Regex matching
            guard let regex = try? NSRegularExpression(pattern: rule.regex, options: []) else {
                continue
            }
            let isMatch = regex.firstMatch(in: command, options: [], range: range) != nil
            guard isMatch else { continue }

            // Exclude matching check
            if let excludePattern = rule.exclude, !excludePattern.isEmpty {
                if let excludeRegex = try? NSRegularExpression(pattern: excludePattern, options: []) {
                    let excludeMatch = excludeRegex.firstMatch(in: command, options: [], range: range) != nil
                    if excludeMatch {
                        continue
                    }
                }
            }

            matchedRules.append(rule)
        }

        return matchedRules
    }
}
