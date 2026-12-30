import AppKit
import IslandCore
import XCTest
@testable import IslandApp
@testable import IslandIntegrations

final class ProviderPetTests: XCTestCase {
    func testModelWinsOverHostAndMatchesNamespacedVersions() {
        let cases: [(String, ProviderPet)] = [
            ("openai/gpt-5.5", .openAI), ("Opus 5.5", .claude), ("Claude Sonnet 4", .claude),
            ("us.anthropic.claude-3-5-sonnet", .claude), ("google/gemini-3-pro", .gemini),
            ("deepseek-r1", .deepSeek), ("openai/claude-opus", .claude), ("MiniMax-M2", .miniMax),
            ("Qwen3-Coder", .qwen), ("moonshotai/kimi-k2", .kimi), ("GLM-5", .glm),
            ("xai/grok-4", .grok), ("meta-llama/Llama-3", .llama), ("mistral/codestral", .mistral)
        ]
        for (name, family) in cases {
            XCTAssertEqual(ProviderPet.resolve(agent: "cursor", model: name), family, name)
        }
        XCTAssertEqual(ProviderPet.resolve(agent: "codex", model: ""), .openAI)
        XCTAssertEqual(ProviderPet.resolve(agent: "dsh", model: "auto"), .deepSeek)
        XCTAssertEqual(ProviderPet.resolve(agent: "custom", model: "unrecognized"), .island)
        XCTAssertEqual(ProviderPet.resolve(agent: "hermes", model: "notgpt"), .hermes)
    }

    func testEveryBuiltInAgentHasArtwork() {
        for agent in HookManifest.builtins {
            XCTAssertNotEqual(ProviderPet.resolve(agent: agent, model: ""), .island, agent)
        }
    }

    @MainActor func testDistinctPosesAreCachedAndEachCharacterMoves() async throws {
        var firstFrames = Set<Data>()
        for pet in ProviderPet.allCases {
            let frames = ProviderArtwork.frames(pet)
            XCTAssertEqual(frames.count, 8, pet.rawValue)
            let pixels = try frames.map { try XCTUnwrap($0.dataProvider?.data) as Data }
            XCTAssertGreaterThan(Set(pixels).count, 1, pet.rawValue)
            XCTAssertTrue(firstFrames.insert(pixels[0]).inserted, pet.rawValue)
            XCTAssertTrue(frames[0] === ProviderArtwork.frames(pet)[0])
        }
    }

    @MainActor func testOpenAIKnotKeepsItsSilhouetteAndCentreWhileLightMoves() async throws {
        let frames = ProviderArtwork.frames(.openAI)
        let masks = try frames.map { frame -> [UInt8] in
            let data = try XCTUnwrap(frame.dataProvider?.data) as Data
            XCTAssertEqual(frame.width, 80)
            XCTAssertEqual(frame.height, 80)
            let alpha = stride(from: 3, to: data.count, by: 4).map { data[$0] }
            XCTAssertEqual(Set(alpha), [0, 255])
            // Same 9×9 hard-edged grid and four-pixel padding as the other pets.
            for y in 0..<9 {
                for x in 0..<9 {
                    let origin = (4 + y * 8) * frame.bytesPerRow + (4 + x * 8) * 4
                    let pixel = data[origin..<(origin + 4)]
                    for row in 0..<8 {
                        let start = origin + row * frame.bytesPerRow
                        XCTAssertTrue(data[start..<(start + 32)].elementsEqual(Array(repeating: pixel, count: 8).joined()))
                    }
                }
            }
            return alpha
        }
        let mask = try XCTUnwrap(masks.first)
        XCTAssertTrue(masks.allSatisfy { $0 == mask })
        XCTAssertEqual(mask[40 * 80 + 40], 0)
        XCTAssertTrue(mask.contains(255))
        XCTAssertTrue(ProviderArtwork.frames(.openAI)[0] === frames[0])
    }

    @MainActor func testCompactProjectionReactsToModelButIgnoresVersionsAndText() async {
        let m = IslandModel(preview: true)
        var event = IslandEvent(agent:"cursor", sessionID:"example", phase:.working, tool:"Bash", model:"gpt-5")
        m.receive(event)
        let first = SurfaceSignature(m)
        XCTAssertEqual(first.providerPet, .openAI)
        event.model = "gpt-5.5"
        event.message = "running…"
        m.receive(event)
        XCTAssertEqual(first, SurfaceSignature(m))
        event.model = "claude-opus"
        m.receive(event)
        XCTAssertEqual(SurfaceSignature(m).providerPet, .claude)
        XCTAssertNotEqual(first, SurfaceSignature(m))
        XCTAssertEqual(first.activityTool, SurfaceSignature(m).activityTool)
    }
}
