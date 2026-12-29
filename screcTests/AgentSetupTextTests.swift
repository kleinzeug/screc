import XCTest

final class AgentSetupTextTests: XCTestCase {
    private var skill = ""

    override func setUpWithError() throws {
        let file = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .appending(path: "../screc/Resources/agent-skill.md")
        skill = try String(contentsOf: file, encoding: .utf8)
    }

    private func occurrences(of part: String, in text: String) -> Int {
        text.components(separatedBy: part).count - 1
    }

    func testTheTokenAppearsExactlyOnceAndNeverInTheSkill() {
        let token = AgentPairings().pair(.codex)
        for tool in AgentTool.allCases {
            let text = AgentSetupText(skill: skill, port: 47835).setup(for: tool, token: token)
            XCTAssertEqual(occurrences(of: token, in: text), 1)
            XCTAssertEqual(occurrences(of: "127.0.0.1:47835/mcp", in: text), 1)
            XCTAssertTrue(text.contains(skill.trimmingCharacters(in: .newlines)))
            XCTAssertTrue(text.hasSuffix("\n"), "the last command would wait for Return")
            XCTAssertFalse(AgentSetupText.removal(of: tool).contains("screc_"))
        }
        XCTAssertFalse(skill.contains(AgentPairings.tokenPrefix))
        XCTAssertFalse(skill.contains("Bearer"))
        XCTAssertFalse(skill.contains("SCREC_"), "would end the here-document early")
    }

    func testTheSkillHasFrontMatterAndNamesOnlyToolsThatExist() throws {
        let lines = skill.components(separatedBy: "\n")
        XCTAssertEqual(lines[0], "---")
        XCTAssertEqual(lines[1], "name: screc")
        XCTAssertTrue(lines[2].hasPrefix("description: "))
        XCTAssertFalse(lines[2].dropFirst(13).contains(": "), "not plain YAML any more")
        XCTAssertLessThanOrEqual(lines[2].count, 1024)
        XCTAssertEqual(lines[3], "---")

        // Everything in the skill that is written like a tool.
        let known = Set(AgentToolInfo.Name.allCases.map(\.rawValue))
        let other: Set = ["download_url", "awaiting_user", "card_id", "after_frame"]
        let words = skill.matches(of: /`([a-z]+(?:_[a-z]+)+)`/).map { String($0.1) }
        XCTAssertEqual(Set(words).subtracting(known).subtracting(other), [])
        XCTAssertTrue(words.contains("wait_for_event"))
        // Not built yet; whoever adds one also adds it to the skill.
        for name in ["get_frame", "open_live_stream"] where !known.contains(name) {
            XCTAssertFalse(skill.contains(name))
            XCTAssertFalse(AgentToolInfo.instructions.contains(name))
        }
    }
}
