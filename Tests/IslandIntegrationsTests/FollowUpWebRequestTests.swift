import Foundation
import IslandCore
import XCTest

@testable import IslandIntegrations

/// All browser and transport callbacks below are local fakes. No URL is loaded.
final class FollowUpWebRequestTests: XCTestCase {
    private typealias Demo = SessionFollowUpTests.Demo

    private final class Recorded: @unchecked Sendable {
        private let lock = NSLock()
        private var requests = [(IslandEvent, IslandResponder)]()
        func append(_ event: IslandEvent, _ reply: @escaping IslandResponder) {
            lock.withLock { requests.append((event, reply)) }
        }
        var all: [(IslandEvent, IslandResponder)] { lock.withLock { requests } }
    }

    func testOnlyUnambiguousHTTPSDestinationsAreEligible() {
        let params: HookJSON = [
            "mode": "url", "message": "Continue", "serverName": "docs-server",
            "elicitationId": "a", "url": "https://Login.Example.test:443/private?state=abc%2Fdef",
        ]
        XCTAssertEqual(FollowUpWebDestination(params)?.host, "login.example.test")
        for invalid in [
            "", "javascript:alert(0)", "data:text/plain,hi", "file:///etc/hosts", "custom://example.test/a",
            "http://example.test", "https:example.test", "https:///example.test", "https://localhost/secret",
            "https://test.local", "https://0.0.0.0/", "https://127.1/", "https://[::1]/", "https://user@login.test",
            "https://user:pass@login.test", "https://@login.test", "https://bad.test%40other.test",
            "https://example.test:8080", "https://example.test:", "https://bad.test\\@example.test/",
            "https://example.test/%0A", "https://example.test/%0d", "https://example.test/\n",
            "https://ex ample.test/", "https://-bad.example.test/", "https://login..test", "https://example.test./",
            "https://xn--pple-43d.example.test/", "https://不可用.example.test/", "https://%65xample.test",
            "https://example.test/" + String(repeating: "u", count: 8192),
        ] {
            var bad = params
            bad["url"] = invalid
            XCTAssertNil(FollowUpWebDestination(bad))
        }
        for patch: HookJSON in [
            ["mode": "form"], ["serverName": "https://misleading.test"],
            ["message": "  "], ["requestedSchema": HookJSON()], ["elicitationId": NSNull()],
        ] {
            XCTAssertNil(FollowUpWebDestination(params.merging(patch) { _, new in new }))
        }
    }

    func testReviewOpenAndManualCompletionUseSeparateOneTimeActions() async throws {
        let fixture = try Demo()
        let sender = fixture.sender
        let recorded = Recorded()
        let result = try await sender.send("test-web-accept", to: fixture.session, confirmed: true) { item, respond in
            guard let encoded = try? JSONEncoder().encode(item) else {
                XCTFail()
                return
            }
            let text = String(decoding: encoded, as: UTF8.self)
            for marker in ["https:", "login.example.test", "opaque-", "private-", "request-private", "example_mcp"] {
                XCTAssertFalse(text.contains(marker))
            }
            guard let respond else { return }
            recorded.append(item, respond)
            XCTAssertEqual(item.phase, .approval)
            XCTAssertEqual(item.tool, "MCP")
            XCTAssertEqual(item.metadata["webElicitation"], "true")
            XCTAssertEqual(item.metadata["turnID"], "turn-x")
            XCTAssertNotNil(item.requestID.flatMap(UUID.init(uuidString:)))
            XCTAssertTrue(item.command.isEmpty && item.message.isEmpty && item.questions.isEmpty)
            let request = sender.webRequest(for: item)
            XCTAssertEqual(request?.host, "login.example.test")
            XCTAssertEqual(request?.serverName, "example_mcp")
            XCTAssertEqual(request?.opened, false)
            XCTAssertNil(sender.webConfirmation(for: item))
            for patch in [
                ["source": "hook"], ["turnID": "other"], ["requestID": UUID().uuidString],
                ["webElicitation": "false"], ["jumpOnly": "true"], ["remote": "a"],
            ] {
                var fake = item
                fake.metadata.merge(patch) { _, new in new }
                XCTAssertNil(sender.webRequest(for: fake))
                XCTAssertFalse(
                    sender.openWebRequest(
                        for: fake,
                        confirm: { _ in
                            XCTFail()
                            return true
                        },
                        open: { _ in
                            XCTFail()
                            return true
                        }))
            }
            var fake = item
            fake.timestamp = item.timestamp.addingTimeInterval(-1)
            XCTAssertNil(sender.webRequest(for: fake))
            fake = item
            fake.sessionID = UUID().uuidString
            XCTAssertNil(sender.webRequest(for: fake))
            XCTAssertFalse(
                sender.openWebRequest(
                    for: item, confirm: { _ in false },
                    open: { _ in
                        XCTFail()
                        return true
                    }))
            XCTAssertFalse(sender.openWebRequest(for: item, confirm: { _ in true }, open: { _ in false }))
            XCTAssertNil(sender.webConfirmation(for: item))
            var reviewed: URL?
            XCTAssertTrue(
                sender.openWebRequest(
                    for: item,
                    confirm: { url in
                        reviewed = url
                        XCTAssertEqual(url.path, "/opaque-path")
                        XCTAssertEqual(url.query, "state=opaque-secret")
                        XCTAssertFalse(
                            sender.openWebRequest(
                                for: item,
                                confirm: { _ in
                                    XCTFail()
                                    return true
                                },
                                open: { _ in
                                    XCTFail()
                                    return true
                                }))
                        return true
                    },
                    open: { url in
                        XCTAssertEqual(url, reviewed)
                        XCTAssertNil(sender.webConfirmation(for: item))
                        return true
                    }))
            XCTAssertEqual(sender.webRequest(for: item)?.opened, true)
            XCTAssertFalse(
                sender.openWebRequest(
                    for: item,
                    confirm: { _ in
                        XCTFail()
                        return true
                    },
                    open: { _ in
                        XCTFail()
                        return true
                    }))
            guard let proof = sender.webConfirmation(for: item) else {
                XCTFail()
                return
            }
            XCTAssertEqual(proof.action, .allow)
            XCTAssertFalse(proof.text.isEmpty)
            XCTAssertNil(sender.webConfirmation(for: item))
            respond(proof)
            XCTAssertNil(sender.webRequest(for: item))
            respond(.init(.deny))
        }
        XCTAssertEqual(result, "web test complete")
        XCTAssertEqual(recorded.all.count, 1)
        let event = try XCTUnwrap(recorded.all.first?.0)
        XCTAssertNil(sender.webRequest(for: event))
        XCTAssertNil(sender.webConfirmation(for: event))
    }

    func testHookBridgeCannotPublishWebPrompts() throws {
        let profile = try TemporaryProfile()
        let server = IslandBridge(home: profile.home)
        defer { server.stop() }
        try server.start { _, _ in XCTFail("The hook bridge must not forward a web request") }
        let client = IslandBridgeClient(home: profile.home)
        let forged = IslandEvent(
            agent: "codex", sessionID: "fake", phase: .approval, tool: "MCP",
            metadata: [
                "source": "followup", "followUp": "true", "webElicitation": "true",
                "requestID": UUID().uuidString, "url": "https://example.test/secret",
            ])
        for interactive in [false, true] {
            let reply = try client.exchange([forged], interactive: interactive, timeout: 1)
            XCTAssertEqual(reply.action, .passthrough)
        }
    }

    func testUnsupportedModeUnsafeURLAndStaleContextDoNotReachPanel() async throws {
        let f = try Demo()
        let result = try await f.sender.send("test-web-invalid", to: f.session, confirmed: true) { event, respond in
            XCTAssertFalse(event.phase.interactive)
            XCTAssertNil(respond)
            XCTAssertNil(event.metadata["webElicitation"])
            XCTAssertFalse(event.message.contains("opaque-"))
        }
        XCTAssertEqual(result, "web test complete")
    }

    func testOrdinaryApprovalAndCopiedProofAsFeedbackCannotContinue() async throws {
        for action in ["approve", "opened", "feedback", "skip", "deny"] {
            let f = try Demo()
            let sender = f.sender
            let result = try await sender.send("test-web-" + action, to: f.session, confirmed: true) { e, reply in
                guard let reply else { return }
                if action == "opened" || action == "feedback" {
                    XCTAssertTrue(sender.openWebRequest(for: e, confirm: { _ in true }, open: { _ in true }))
                }
                switch action {
                case "skip": reply(.init(.passthrough))
                case "deny": reply(.init(.deny))
                case "feedback":
                    guard let proof = sender.webConfirmation(for: e) else {
                        XCTFail()
                        return
                    }
                    reply(.init(.feedback, text: proof.text))
                default: reply(.init(.allow))
                }
                XCTAssertNil(sender.webRequest(for: e))
            }
            XCTAssertEqual(result, "web test complete")
        }
    }

    func testSimultaneousRequestsCannotExchangeConfirmations() async throws {
        let f = try Demo()
        let sender = f.sender
        let recorded = Recorded()
        let result = try await sender.send("test-web-two", to: f.session, confirmed: true) { e, reply in
            guard let reply else { return }
            recorded.append(e, reply)
            let items = recorded.all
            guard items.count == 2 else { return }
            XCTAssertNotEqual(items[0].0.requestID, items[1].0.requestID)
            XCTAssertEqual(
                items.map { sender.webRequest(for: $0.0)?.host }, ["login.example.test", "other.example.test"])
            for (event, _) in items {
                XCTAssertTrue(sender.openWebRequest(for: event, confirm: { _ in true }, open: { _ in true }))
            }
            guard let first = sender.webConfirmation(for: items[0].0),
                let second = sender.webConfirmation(for: items[1].0)
            else {
                XCTFail()
                return
            }
            XCTAssertNotEqual(first, second)
            items[0].1(second)
            items[1].1(first)
        }
        XCTAssertEqual(result, "web test complete")
        XCTAssertEqual(recorded.all.count, 2)
    }

    func testResolvedTimeoutAndCancellationInvalidateBeforeCallbacks() async throws {
        for action in ["resolved", "timeout", "cancel"] {
            let f = try Demo(duration: action == "timeout" ? 1.5 : 8)
            let sender = f.sender
            let recorded = Recorded()
            let invalidated = expectation(description: "pending link removed")
            do {
                let value = try await sender.send(
                    "test-web-" + action, to: f.session, confirmed: true,
                    onEvent: { e, reply in
                        guard let reply else { return }
                        recorded.append(e, reply)
                        XCTAssertNotNil(sender.webRequest(for: e))
                        if action == "cancel" {
                            XCTAssertFalse(
                                sender.openWebRequest(
                                    for: e,
                                    confirm: { _ in
                                        sender.cancel(e.key)
                                        return true
                                    },
                                    open: { _ in
                                        XCTFail("cancelled during review")
                                        return true
                                    }))
                            XCTAssertNil(sender.webRequest(for: e))
                        }
                    },
                    onCancel: { id in
                        guard let (e, reply) = recorded.all.first else {
                            XCTFail()
                            return
                        }
                        XCTAssertEqual(e.requestID, id)
                        XCTAssertNil(sender.webRequest(for: e))
                        XCTAssertNil(sender.webConfirmation(for: e))
                        XCTAssertFalse(
                            sender.openWebRequest(
                                for: e,
                                confirm: { _ in
                                    XCTFail()
                                    return true
                                },
                                open: { _ in
                                    XCTFail()
                                    return true
                                }))
                        reply(.init(.allow))
                        invalidated.fulfill()
                    })
                XCTAssertEqual(action, "resolved")
                XCTAssertEqual(value, "web test complete")
            } catch FollowUpError.timedOut { XCTAssertEqual(action, "timeout") } catch FollowUpError.cancelled {
                XCTAssertEqual(action, "cancel")
            }
            await fulfillment(of: [invalidated], timeout: 1)
            XCTAssertEqual(recorded.all.count, 1)
        }
    }
}
