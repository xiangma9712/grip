import Foundation

public struct ShellSplitResult: Sendable, Equatable {
    public let segments: [String]
    public let hasParseError: Bool
    public let isCompound: Bool

    public init(segments: [String], hasParseError: Bool, isCompound: Bool) {
        self.segments = segments
        self.hasParseError = hasParseError
        self.isCompound = isCompound
    }
}

/// Quote- and escape-aware POSIX shell compound command splitter.
/// Splits on top-level `&&`, `||`, `|&`, `|`, `;`, newlines, and standalone `&` (excluding redirections such as `2>&1`, `<&`, `&>`, `&>>`),
/// extracts `$(...)`, backtick `` `...` ``, `<(...)`, and `>(...)` substitutions (including inside double quotes, excluding arithmetic `$((...))` expressions themselves while still scanning inside them),
/// and unwraps matching `(...)` subshell and `{ ... }` brace groups.
public enum ShellCommandSplitter {
    private static let maxDepth = 16

    public static func split(_ command: String) -> ShellSplitResult {
        let trimmed = command.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            return ShellSplitResult(segments: [], hasParseError: false, isCompound: false)
        }
        return parse(chars: Array(trimmed), depth: 0)
    }

    private struct SubstitutionResult {
        let nextIndex: Int
        let rawSlice: String
        let nestedSegments: [String]
        let hasParseError: Bool
        let isCompound: Bool
    }

    private struct BalancedResult {
        let closeIndex: Int?
        let rawSlice: String
        let innerChars: [Character]
        let hasParseError: Bool
    }

    private static func parse(chars: [Character], depth: Int) -> ShellSplitResult {
        if depth > maxDepth {
            let fallback = String(chars).trimmingCharacters(in: .whitespacesAndNewlines)
            return ShellSplitResult(
                segments: fallback.isEmpty ? [] : [fallback],
                hasParseError: true,
                isCompound: false
            )
        }

        var topLevelSegments: [String] = []
        var nestedSegments: [String] = []
        var current = ""
        var hasParseError = false
        var isCompound = false
        var parenDepth = 0
        var braceDepth = 0
        var i = 0

        func flushCurrent() {
            let trimmed = current.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty {
                topLevelSegments.append(trimmed)
            }
            current = ""
        }

        while i < chars.count {
            let ch = chars[i]

            // 1. Single quotes: literal until closing quote (no escapes, no substitutions).
            if ch == "'" {
                current.append(ch)
                i += 1
                var closed = false
                while i < chars.count {
                    let inner = chars[i]
                    current.append(inner)
                    i += 1
                    if inner == "'" {
                        closed = true
                        break
                    }
                }
                if !closed {
                    hasParseError = true
                }
                continue
            }

            // 2. Double quotes: respect backslash escapes and extract $(...) / `...` substitutions.
            if ch == "\"" {
                current.append(ch)
                i += 1
                var closed = false
                while i < chars.count {
                    let inner = chars[i]
                    if inner == "\\" {
                        current.append(inner)
                        i += 1
                        if i < chars.count {
                            current.append(chars[i])
                            i += 1
                        } else {
                            hasParseError = true
                        }
                        continue
                    }
                    if inner == "\"" {
                        current.append(inner)
                        i += 1
                        closed = true
                        break
                    }
                    if inner == "$" && i + 1 < chars.count && chars[i + 1] == "(" {
                        let sub = consumeCommandSubstitution(chars: chars, start: i, depth: depth)
                        current.append(sub.rawSlice)
                        nestedSegments.append(contentsOf: sub.nestedSegments)
                        if sub.hasParseError { hasParseError = true }
                        if sub.isCompound { isCompound = true }
                        i = sub.nextIndex
                        continue
                    }
                    if inner == "`" {
                        let sub = consumeBacktickSubstitution(chars: chars, start: i, depth: depth)
                        current.append(sub.rawSlice)
                        nestedSegments.append(contentsOf: sub.nestedSegments)
                        if sub.hasParseError { hasParseError = true }
                        if sub.isCompound { isCompound = true }
                        i = sub.nextIndex
                        continue
                    }
                    current.append(inner)
                    i += 1
                }
                if !closed {
                    hasParseError = true
                }
                continue
            }

            // 3. Backslash escape outside quotes (including line continuation `\\\n`).
            if ch == "\\" {
                current.append(ch)
                i += 1
                if i < chars.count {
                    current.append(chars[i])
                    i += 1
                } else {
                    hasParseError = true
                }
                continue
            }

            // 4. Command substitution `$(...)` or arithmetic expansion `$((...))`.
            if ch == "$" && i + 1 < chars.count && chars[i + 1] == "(" {
                let sub = consumeCommandSubstitution(chars: chars, start: i, depth: depth)
                current.append(sub.rawSlice)
                nestedSegments.append(contentsOf: sub.nestedSegments)
                if sub.hasParseError { hasParseError = true }
                if sub.isCompound { isCompound = true }
                i = sub.nextIndex
                continue
            }

            // 5. Backtick command substitution `` `...` ``.
            if ch == "`" {
                let sub = consumeBacktickSubstitution(chars: chars, start: i, depth: depth)
                current.append(sub.rawSlice)
                nestedSegments.append(contentsOf: sub.nestedSegments)
                if sub.hasParseError { hasParseError = true }
                if sub.isCompound { isCompound = true }
                i = sub.nextIndex
                continue
            }

            // 6. Process substitution `<(...)` or `>(...)`.
            if (ch == "<" || ch == ">") && i + 1 < chars.count && chars[i + 1] == "(" {
                let balanced = consumeBalancedParen(chars: chars, openParenIndex: i + 1)
                current.append(ch)
                current.append(balanced.rawSlice)
                if balanced.hasParseError || balanced.closeIndex == nil {
                    hasParseError = true
                } else {
                    let subResult = parse(chars: balanced.innerChars, depth: depth + 1)
                    nestedSegments.append(contentsOf: subResult.segments)
                    if subResult.hasParseError { hasParseError = true }
                    isCompound = true
                }
                i = (balanced.closeIndex.map { $0 + 1 }) ?? chars.count
                continue
            }

            // 7. Grouping parentheses `(` and `)`.
            if ch == "(" {
                parenDepth += 1
                current.append(ch)
                i += 1
                continue
            }
            if ch == ")" {
                if parenDepth == 0 {
                    hasParseError = true
                } else {
                    parenDepth -= 1
                }
                current.append(ch)
                i += 1
                continue
            }

            // 8. Grouping braces `{ ... }` (only at command start / end with whitespace delimiters).
            if parenDepth == 0 && ch == "{" && isBlank(current) && i + 1 < chars.count && isShellWhitespace(chars[i + 1]) {
                braceDepth += 1
                current.append(ch)
                i += 1
                continue
            }
            if parenDepth == 0 && braceDepth > 0 && ch == "}" && canCloseBrace(current: current) {
                braceDepth -= 1
                current.append(ch)
                i += 1
                continue
            }

            // 9. Top-level command separators (outside grouping parens and braces).
            if parenDepth == 0 && braceDepth == 0 {
                if ch == "&" && i + 1 < chars.count && chars[i + 1] == "&" {
                    flushCurrent()
                    isCompound = true
                    i += 2
                    continue
                }
                if ch == "|" && i + 1 < chars.count && chars[i + 1] == "|" {
                    flushCurrent()
                    isCompound = true
                    i += 2
                    continue
                }
                if ch == "|" && i + 1 < chars.count && chars[i + 1] == "&" {
                    flushCurrent()
                    isCompound = true
                    i += 2
                    continue
                }
                if ch == "|" || ch == ";" || isNewline(ch) {
                    flushCurrent()
                    isCompound = true
                    i += 1
                    continue
                }
                if ch == "&" {
                    // Preserve redirections: `2>&1`, `>&2`, `0<&-`, `&>`, `&>>`.
                    let precededByRedirect = i > 0 && (chars[i - 1] == ">" || chars[i - 1] == "<")
                    let followedByRedirect = i + 1 < chars.count && chars[i + 1] == ">"
                    if precededByRedirect {
                        current.append(ch)
                        i += 1
                        continue
                    }
                    if followedByRedirect {
                        current.append(ch)
                        current.append(chars[i + 1])
                        i += 2
                        continue
                    }
                    flushCurrent()
                    isCompound = true
                    i += 1
                    continue
                }
            }

            current.append(ch)
            i += 1
        }

        if parenDepth != 0 || braceDepth != 0 {
            hasParseError = true
        }
        flushCurrent()

        var allSegments: [String] = []
        for segment in topLevelSegments {
            let segChars = Array(segment)
            if let unwrapped = unwrapOuterGroup(chars: segChars) {
                let innerResult = parse(chars: unwrapped.inner, depth: depth + 1)
                allSegments.append(contentsOf: innerResult.segments)
                if innerResult.hasParseError { hasParseError = true }
                isCompound = true
                // If trailing redirections or tokens follow the closed group, also keep the outer segment.
                if unwrapped.hasTrailingTokens {
                    allSegments.append(segment)
                }
            } else {
                allSegments.append(segment)
            }
        }
        allSegments.append(contentsOf: nestedSegments)

        // Deduplicate identical segments while preserving encounter order.
        var seen = Set<String>()
        var uniqueSegments: [String] = []
        for seg in allSegments {
            let trimmed = seg.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty, seen.insert(trimmed).inserted else { continue }
            uniqueSegments.append(trimmed)
        }

        if uniqueSegments.count > 1 {
            isCompound = true
        }

        return ShellSplitResult(
            segments: uniqueSegments,
            hasParseError: hasParseError,
            isCompound: isCompound
        )
    }

    private static func consumeCommandSubstitution(chars: [Character], start: Int, depth: Int) -> SubstitutionResult {
        // start points to `$`, start + 1 points to `(`.
        let outerBalanced = consumeBalancedParen(chars: chars, openParenIndex: start + 1)
        let rawSlice = "$" + outerBalanced.rawSlice

        guard let outerClose = outerBalanced.closeIndex, !outerBalanced.hasParseError else {
            return SubstitutionResult(
                nextIndex: chars.count,
                rawSlice: rawSlice,
                nestedSegments: [],
                hasParseError: true,
                isCompound: true
            )
        }

        // Distinguish arithmetic expansion `$((...))` from command substitution `$( (cmd) )`.
        if start + 2 < outerClose && chars[start + 2] == "(" {
            let innerBalanced = consumeBalancedParen(chars: chars, openParenIndex: start + 2)
            if let innerClose = innerBalanced.closeIndex, innerClose == outerClose - 1, !innerBalanced.hasParseError {
                // Arithmetic expansion: ignore arithmetic expression itself, but scan inside for nested command substitutions.
                let nested = scanEmbeddedSubstitutions(chars: innerBalanced.innerChars, depth: depth + 1)
                return SubstitutionResult(
                    nextIndex: outerClose + 1,
                    rawSlice: rawSlice,
                    nestedSegments: nested.segments,
                    hasParseError: nested.hasParseError,
                    isCompound: !nested.segments.isEmpty
                )
            }
        }

        let innerResult = parse(chars: outerBalanced.innerChars, depth: depth + 1)
        return SubstitutionResult(
            nextIndex: outerClose + 1,
            rawSlice: rawSlice,
            nestedSegments: innerResult.segments,
            hasParseError: innerResult.hasParseError,
            isCompound: true
        )
    }

    private static func consumeBacktickSubstitution(chars: [Character], start: Int, depth: Int) -> SubstitutionResult {
        var raw = "`"
        var inner = ""
        var i = start + 1
        var closed = false
        var hasParseError = false

        while i < chars.count {
            let ch = chars[i]
            if ch == "\\" {
                raw.append(ch)
                i += 1
                if i < chars.count {
                    let next = chars[i]
                    raw.append(next)
                    // Inside backticks POSIX shells strip `\` before `$`, `` ` ``, and `\`.
                    if next == "$" || next == "`" || next == "\\" {
                        inner.append(next)
                    } else {
                        inner.append("\\")
                        inner.append(next)
                    }
                    i += 1
                } else {
                    hasParseError = true
                }
                continue
            }
            if ch == "`" {
                raw.append(ch)
                i += 1
                closed = true
                break
            }
            raw.append(ch)
            inner.append(ch)
            i += 1
        }

        if !closed {
            return SubstitutionResult(
                nextIndex: chars.count,
                rawSlice: raw,
                nestedSegments: [],
                hasParseError: true,
                isCompound: true
            )
        }

        let innerResult = parse(chars: Array(inner), depth: depth + 1)
        return SubstitutionResult(
            nextIndex: i,
            rawSlice: raw,
            nestedSegments: innerResult.segments,
            hasParseError: hasParseError || innerResult.hasParseError,
            isCompound: true
        )
    }

    /// Scans an arithmetic expression `$((...))` for embedded `$(...)` or backtick command substitutions.
    private static func scanEmbeddedSubstitutions(chars: [Character], depth: Int) -> (segments: [String], hasParseError: Bool) {
        var segments: [String] = []
        var hasParseError = false
        var i = 0

        while i < chars.count {
            let ch = chars[i]
            if ch == "'" {
                i += 1
                var closed = false
                while i < chars.count {
                    if chars[i] == "'" {
                        closed = true
                        i += 1
                        break
                    }
                    i += 1
                }
                if !closed { hasParseError = true }
                continue
            }
            if ch == "\\" {
                i += 1
                if i < chars.count {
                    i += 1
                } else {
                    hasParseError = true
                }
                continue
            }
            if ch == "$" && i + 1 < chars.count && chars[i + 1] == "(" {
                let sub = consumeCommandSubstitution(chars: chars, start: i, depth: depth)
                segments.append(contentsOf: sub.nestedSegments)
                if sub.hasParseError { hasParseError = true }
                i = sub.nextIndex
                continue
            }
            if ch == "`" {
                let sub = consumeBacktickSubstitution(chars: chars, start: i, depth: depth)
                segments.append(contentsOf: sub.nestedSegments)
                if sub.hasParseError { hasParseError = true }
                i = sub.nextIndex
                continue
            }
            i += 1
        }

        return (segments, hasParseError)
    }

    private static func consumeBalancedParen(chars: [Character], openParenIndex: Int) -> BalancedResult {
        var depth = 0
        var i = openParenIndex
        var hasParseError = false

        while i < chars.count {
            let ch = chars[i]
            if ch == "'" {
                i += 1
                var closed = false
                while i < chars.count {
                    if chars[i] == "'" {
                        closed = true
                        i += 1
                        break
                    }
                    i += 1
                }
                if !closed { hasParseError = true }
                continue
            }
            if ch == "\"" {
                i += 1
                var closed = false
                while i < chars.count {
                    if chars[i] == "\\" {
                        i += 1
                        if i < chars.count {
                            i += 1
                        } else {
                            hasParseError = true
                        }
                        continue
                    }
                    if chars[i] == "\"" {
                        closed = true
                        i += 1
                        break
                    }
                    i += 1
                }
                if !closed { hasParseError = true }
                continue
            }
            if ch == "\\" {
                i += 1
                if i < chars.count {
                    i += 1
                } else {
                    hasParseError = true
                }
                continue
            }
            if ch == "`" {
                i += 1
                var closed = false
                while i < chars.count {
                    if chars[i] == "\\" {
                        i += 1
                        if i < chars.count {
                            i += 1
                        } else {
                            hasParseError = true
                        }
                        continue
                    }
                    if chars[i] == "`" {
                        closed = true
                        i += 1
                        break
                    }
                    i += 1
                }
                if !closed { hasParseError = true }
                continue
            }
            if ch == "(" {
                depth += 1
            } else if ch == ")" {
                depth -= 1
                if depth == 0 {
                    let raw = String(chars[openParenIndex...i])
                    let inner = Array(chars[(openParenIndex + 1)..<i])
                    return BalancedResult(closeIndex: i, rawSlice: raw, innerChars: inner, hasParseError: hasParseError)
                }
            }
            i += 1
        }

        let raw = String(chars[openParenIndex..<chars.count])
        let inner = openParenIndex + 1 < chars.count ? Array(chars[(openParenIndex + 1)..<chars.count]) : []
        return BalancedResult(closeIndex: nil, rawSlice: raw, innerChars: inner, hasParseError: true)
    }

    private static func findMatchingCloseBrace(chars: [Character], openBraceIndex: Int) -> Int? {
        var depth = 0
        var i = openBraceIndex
        var segmentPrefix = ""

        while i < chars.count {
            let ch = chars[i]
            if ch == "'" {
                segmentPrefix.append(ch)
                i += 1
                while i < chars.count {
                    let inner = chars[i]
                    segmentPrefix.append(inner)
                    i += 1
                    if inner == "'" { break }
                }
                continue
            }
            if ch == "\"" {
                segmentPrefix.append(ch)
                i += 1
                while i < chars.count {
                    let inner = chars[i]
                    if inner == "\\" {
                        segmentPrefix.append(inner)
                        i += 1
                        if i < chars.count {
                            segmentPrefix.append(chars[i])
                            i += 1
                        }
                        continue
                    }
                    segmentPrefix.append(inner)
                    i += 1
                    if inner == "\"" { break }
                }
                continue
            }
            if ch == "\\" {
                segmentPrefix.append(ch)
                i += 1
                if i < chars.count {
                    segmentPrefix.append(chars[i])
                    i += 1
                }
                continue
            }
            if ch == "{" && isBlank(segmentPrefix) && i + 1 < chars.count && isShellWhitespace(chars[i + 1]) {
                depth += 1
                segmentPrefix.append(ch)
                i += 1
                continue
            }
            if ch == "}" && depth > 0 && canCloseBrace(current: segmentPrefix) {
                depth -= 1
                if depth == 0 {
                    return i
                }
                segmentPrefix.append(ch)
                i += 1
                continue
            }
            if ch == ";" || isNewline(ch) || ch == "|" || ch == "&" {
                segmentPrefix = ""
            } else {
                segmentPrefix.append(ch)
            }
            i += 1
        }
        return nil
    }

    private static func unwrapOuterGroup(chars: [Character]) -> (inner: [Character], hasTrailingTokens: Bool)? {
        guard !chars.isEmpty else { return nil }

        if chars[0] == "(" {
            let balanced = consumeBalancedParen(chars: chars, openParenIndex: 0)
            guard let closeIdx = balanced.closeIndex, !balanced.hasParseError else {
                return nil
            }
            let hasTrailing = closeIdx < chars.count - 1
            return (balanced.innerChars, hasTrailing)
        }

        if chars[0] == "{", chars.count >= 2, isShellWhitespace(chars[1]) {
            guard let closeIdx = findMatchingCloseBrace(chars: chars, openBraceIndex: 0) else {
                return nil
            }
            let inner = Array(chars[1..<closeIdx])
            let hasTrailing = closeIdx < chars.count - 1
            return (inner, hasTrailing)
        }

        return nil
    }

    private static func isNewline(_ ch: Character) -> Bool {
        return ch == "\n" || ch == "\r\n" || ch == "\r"
    }

    private static func isShellWhitespace(_ ch: Character) -> Bool {
        return ch == " " || ch == "\t" || isNewline(ch)
    }

    private static func isBlank(_ s: String) -> Bool {
        return s.allSatisfy { isShellWhitespace($0) }
    }

    private static func canCloseBrace(current: String) -> Bool {
        guard let last = current.last else { return true }
        return isShellWhitespace(last) || last == ";"
    }
}
