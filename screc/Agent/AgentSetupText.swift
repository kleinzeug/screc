import Foundation

/// What Settings copies: shell commands that install the skill and register
/// the server. The sandbox keeps screc from editing other tools' files itself.
struct AgentSetupText {
    /// The contents of `SKILL.md`, the same for every tool.
    let skill: String
    let port: UInt16

    static var bundledSkill: String {
        Bundle.main.url(forResource: "agent-skill", withExtension: "md")
            .flatMap { try? String(contentsOf: $0, encoding: .utf8) } ?? ""
    }

    private var url: String { "http://127.0.0.1:\(port)/mcp" }

    /// Can be run again at any time; the last one counts.
    func setup(for tool: AgentTool, token: String) -> String {
        let folder = Self.skillFolder(of: tool)
        let install = """
            mkdir -p "\(folder)" && cat > "\(folder)/SKILL.md" <<'SCREC_SKILL'
            \(skill.trimmingCharacters(in: .newlines))
            SCREC_SKILL

            """
        // The server is replaced: neither tool overwrites an existing entry.
        let register = switch tool {
        case .claudeCode:
            """
            claude mcp remove --scope user screc >/dev/null 2>&1
            claude mcp add-json --scope user screc '{"type":"http","url":"\(url)","headers":{"Authorization":"Bearer \(token)"},"timeout":3600000}'

            """
        case .codex:
            // `codex mcp add` can set neither the header nor the timeout.
            """
            codex mcp remove screc >/dev/null 2>&1
            mkdir -p "\(Self.codexHome)" && cat >> "\(Self.codexHome)/config.toml" <<'SCREC_MCP'

            [mcp_servers.screc]
            url = "\(url)"
            http_headers = { Authorization = "Bearer \(token)" }
            tool_timeout_sec = 3600
            SCREC_MCP
            chmod 600 "\(Self.codexHome)/config.toml"

            """
        }
        return install + register
    }

    /// Undoes `setup`.
    static func removal(of tool: AgentTool) -> String {
        let command = switch tool {
        case .claudeCode: "claude mcp remove --scope user screc"
        case .codex: "codex mcp remove screc"
        }
        return "\(command); rm -r \"\(skillFolder(of: tool))\"\n"
    }

    private static let codexHome = "${CODEX_HOME:-$HOME/.codex}"

    private static func skillFolder(of tool: AgentTool) -> String {
        switch tool {
        case .claudeCode: "${CLAUDE_CONFIG_DIR:-$HOME/.claude}/skills/screc"
        case .codex: "$HOME/.agents/skills/screc"
        }
    }
}
