# grip 🔒

**grip** is a high-performance Swift CLI tool providing advanced, agentic permission control for AI agents (such as Antigravity `agy`, Claude Code, Goose, etc.) executing terminal commands.

It evaluates command execution requests against rules defined in `~/.config/grip/grip.yaml` and `.agents/grip.yaml` via `PreToolUse` hooks (`.agents/hooks.json` or `~/.gemini/config/hooks.json`).

---

## ⚡ Installation & Quick Start

### Install via `mise`

Install and version-pin `grip` directly from GitHub releases using [mise](https://mise.jdx.dev/):

```bash
mise use -g github:xiangma9712/grip
```

Or declare it in `~/.config/mise/config.toml`:

```toml
[tools]
"github:xiangma9712/grip" = "latest"
```

### Download Pre-built Binary via `gh` CLI

You can download the latest release binary directly using GitHub CLI and install it to `~/.local/bin`:

```bash
# Download the latest binary release
gh release download --repo xiangma9712/grip -p "*"

# Extract and install to ~/.local/bin (no sudo required)
tar -xzvf grip-macOS-arm64.tar.gz
mkdir -p ~/.local/bin
mv grip ~/.local/bin/
```

> **Note**: Make sure `~/.local/bin` is in your `PATH`. If not, add `export PATH="$HOME/.local/bin:$PATH"` to your `~/.zshrc` or `~/.bashrc`.

### Build from Source

Requirements: macOS 15.0+ with Xcode 16+ & Swift 6.0+

```bash
git clone https://github.com/xiangma9712/grip.git
cd grip
swift build -c release
mkdir -p ~/.local/bin
cp .build/release/grip ~/.local/bin/
```

---

## 🌟 Key Features & Decision Hierarchy

### 1. Multi-layered Evaluation Engine
- **Regex Matcher**: Pattern matching via `regex` field.
- **Exclude Filter**: Exclude specific safe sub-commands using `exclude` field.
- **Compound Shell Command Splitting**: Splits commands on `&&`, `||`, `|&`, `|`, `;`, newlines, and standalone `&` (while respecting quotes, escapes, redirections like `2>&1` / `&>`, grouping `(...)` / `{ ... }`, and command/process substitutions `$(...)`, backticks, `<(...)`, `>(...)`), evaluating every segment and selecting the strictest decision. Malformed shell syntax (e.g. unclosed quotes) is escalated to at least `ask`.
- **Deterministic Decisions**: Rule-based immediate decisions (`allow`, `ask`, `force_ask`, `deny`).
- **Agentic Decisions**: **Apple Foundation Model** AI evaluation (`allow_read`, `allow_low_risk`) with a configurable non-blocking timeout (`agentic_timeout`, default `5.0` seconds) that falls back to heuristic evaluation on timeout or error.

### 2. Precedence & Decision Hierarchy
1. **Deny-First Precedence (Strictness Priority)**:
   - When multiple rules or command segments match, the strictest decision is always selected: `deny` > `force_ask` > `ask` > `allow`.
   - `force_ask` tells Antigravity to always prompt the user, ignoring cached "Always Allow" permissions.
2. **Deterministic Over Agentic**:
   - If both deterministic and agentic rules match, **deterministic rules take priority**.
   - Agentic evaluation (Apple Foundation Models) triggers only when no deterministic rule resolves the decision.
3. **Global + Workspace Merging**:
   - By default, `grip` merges global rules (`~/.config/grip/grip.yaml`) with the nearest workspace config (`.agents/grip.yaml` or `grip.yaml`, discovered upward from the payload's `cwd` field or process CWD).
   - Because strictness priority applies across merged rules, global `deny` and `force_ask` guardrails stay active even when a project adds its own `allow` rules.
   - Set `inherit_global: false` in a workspace `grip.yaml` to opt out of merging global rules.
   - Passing `-c` / `--config <path>` loads only the specified file.

---

## 📄 Configuration (`.agents/grip.yaml`)

```yaml
default_decision: ask

# Merge global rules from ~/.config/grip/grip.yaml (default: true)
# inherit_global: true

# Timeout in seconds for Apple Foundation Models evaluation (default: 5.0)
# agentic_timeout: 5.0

rules:
  # 1. Deterministic Deny Rules
  - name: "Block force push to main"
    regex: "^git push (--force|-f) .* (main|master)"
    decision: deny

  # 2. Exclude Filter
  - name: "Deny rm -rf except scratch/tmp"
    regex: "^rm -rf"
    exclude: "^rm -rf (\\./)?(scratch|tmp|\\.build)/"
    decision: deny

  # 3. Deterministic Allow Rules
  - name: "Allow read-only git operations"
    regex: "^git (status|log|diff|show|branch)"
    decision: allow

  # 4. Agentic Decision Rules (Apple Foundation Models)
  - name: "AI Check for read-only status commands"
    regex: "^(cat|ls|pwd|echo|find|grep|rg)"
    agentic: allow_read

  - name: "AI Check for low-risk project scripts"
    regex: "^(npm|yarn|swift|make)"
    agentic: allow_low_risk

  # 5. Force confirmation (ignores cached "Always Allow" in agy)
  - name: "Force confirmation for sudo privilege escalation"
    regex: "^sudo "
    decision: force_ask
```

---

## 🪝 Agent Hook Integration

### Antigravity (`agy`) Native Integration (`.agents/hooks.json` or `~/.gemini/config/hooks.json`)

Configure `grip` directly with Antigravity's `PreToolUse` + `matcher` schema (no wrapper script required):

```json
{
  "grip-permission-control": {
    "PreToolUse": [
      {
        "matcher": "run_command",
        "hooks": [
          {
            "type": "command",
            "command": "grip --format agy",
            "timeout": 10
          }
        ]
      }
    ]
  }
}
```

When invoked with `--format agy` (or automatically when stdin JSON has `"hookEventName": "PreToolUse"`):
- **Clean stdout**: All verbose, diagnostic, and agentic logs are written to `stderr`; `stdout` contains pure JSON only.
- **Strict protojson output**: Emits ONLY `{"decision":"...","reason":"..."}` (omits `allowed`, `primaryRule`, and `message`).
- **Always exits `0`**: Antigravity treats non-zero exit codes from user/workspace `PreToolUse` hooks as fail-open errors, so `grip` always exits `0` in `agy` mode and communicates policy via JSON.
- **`cwd` resolution**: Reads the payload's `cwd` (falling back to `workspacePaths[0]`) to locate `.agents/grip.yaml` even when `agy` launches the hook from `~/.gemini/config`.
- **`allow` → `auto_approve` mapping**: In Antigravity `PreToolUse`, `"allow"` is a pass-through to normal permission checks, while `"auto_approve"` skips prompts when default policy would ask. `grip` keeps `grip.yaml` portable (`allow`, `ask`, `force_ask`, `deny`) and maps `allow` to `"auto_approve"` in `agy` mode by default. Pass `--agy-passthrough-allow` if you want `allow` to emit `"allow"` instead.
- **Non-command tool pass-through**: If a non-shell tool payload (e.g. `read_file`) has no command, `agy` mode emits `{"decision":"allow","reason":"..."}` and exits `0`.

### Input Payload Support

`grip` accepts mixed-type JSON hook payloads from:
- **Antigravity `PreToolUse`**: `toolCall.args.CommandLine` (plus `commandLine`, `command`, `cmd`) and `cwd` / `workspacePaths`
- **Claude Code `PreToolUse`**: `tool_input.command` (plus `tool_input.cmd`) and `cwd`
- **Legacy / generic**: `command`, `input.command`, `args` array, or plain text on stdin

### Standard JSON Output (`--json` / `--format json`)

When invoked with `--json` (without `agy` `PreToolUse` auto-detection) or `--format json`, `grip` outputs the extended JSON payload:

```json
{
  "decision" : "deny",
  "allowed" : false,
  "reason" : "Matched deterministic rule 'Block force push to main' -> deny",
  "primaryRule" : "Block force push to main",
  "message" : "🚫 Command execution blocked by grip security policy: Matched deterministic rule 'Block force push to main' -> deny"
}
```

---

## 🚀 CLI Usage & Exit Codes

```bash
# Evaluate command passed as argument
grip "git status"

# Output extended JSON
grip --json "rm -rf /usr/local"

# Explicit Antigravity PreToolUse mode (always exits 0, emits strict protojson)
echo '{"hookEventName":"PreToolUse","cwd":"/path/to/repo","toolCall":{"name":"run_command","args":{"CommandLine":"git status"}}}' | grip --format agy

# Emit "allow" (pass-through) instead of "auto_approve" in agy mode
grip --format agy --agy-passthrough-allow "git status"

# Auto-detect agy mode via hookEventName == "PreToolUse"
echo '{"hookEventName":"PreToolUse","toolCall":{"name":"run_command","args":{"CommandLine":"sudo ls"}}}' | grip

# Pipe Claude Code hook payload
echo '{"hook_event_name":"PreToolUse","tool_name":"Bash","tool_input":{"command":"git status","timeout":120000}}' | grip --json
```

### Exit Codes

| Mode | `allow` | `ask` / `force_ask` | `deny` |
| --- | --- | --- | --- |
| Default text / `--format json` | `0` | `1` | `2` |
| `--format agy` (or auto-detected `PreToolUse`) | `0` | `0` | `0` |

---

## 📜 License

[CC0 1.0 Universal (Public Domain Dedication)](LICENSE)
