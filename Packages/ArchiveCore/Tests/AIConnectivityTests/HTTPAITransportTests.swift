//
//  HTTPAITransportTests.swift
//  AIConnectivityTests
//
//  5.0 C-02: the BYOK transport, against a stub URLProtocol (no real network):
//  the exact request per provider, the streamed answer, partial and error
//  states, redirect refusal, the key kept out of every message, and a full
//  run through AIRequestCoordinator.
//

import XCTest
@testable import AIConnectivity
@testable import ArchiveCore

final class StubAIProtocol: URLProtocol {
    struct Reply {
        var status: Int = 200
        var headers: [String: String] = ["content-type": "text/event-stream"]
        var body: String = ""
        var redirectTo: URL?
    }

    nonisolated(unsafe) static var reply = Reply()
    nonisolated(unsafe) static var requests: [URLRequest] = []
    static let lock = NSLock()

    static func reset(_ r: Reply) { lock.withLock { reply = r; requests = [] } }
    static var seen: [URLRequest] { lock.withLock { requests } }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        var recorded = request
        if recorded.httpBody == nil, let stream = request.httpBodyStream {
            stream.open()
            var data = Data()
            var buffer = [UInt8](repeating: 0, count: 4096)
            while stream.hasBytesAvailable {
                let n = stream.read(&buffer, maxLength: buffer.count)
                if n <= 0 { break }
                data.append(buffer, count: n)
            }
            stream.close()
            recorded.httpBody = data
        }
        let reply = Self.lock.withLock { () -> Reply in
            Self.requests.append(recorded)
            return Self.reply
        }
        let url = request.url!
        if let target = reply.redirectTo {
            let response = HTTPURLResponse(url: url, statusCode: 302, httpVersion: "HTTP/1.1",
                                           headerFields: ["location": target.absoluteString])!
            client?.urlProtocol(self, wasRedirectedTo: URLRequest(url: target), redirectResponse: response)
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocolDidFinishLoading(self)
            return
        }
        let response = HTTPURLResponse(url: url, statusCode: reply.status, httpVersion: "HTTP/1.1",
                                       headerFields: reply.headers)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(reply.body.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}

final class HTTPAITransportTests: XCTestCase {

    private let key = AISecret(Data("test-key-value-123".utf8))

    private func transport() -> HTTPAITransport {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [StubAIProtocol.self]
        return HTTPAITransport(configuration: config)
    }

    private func profile(_ provider: AIProviderKind, host: String = "api.anthropic.com",
                         model: String = "claude-sonnet-5") -> AIProviderProfile {
        AIProviderProfile(provider: provider, endpoint: AIEndpoint(host: host, ownership: .providerOperated), modelID: model)
    }

    private func request(_ p: AIProviderProfile, maxOutput: Int = 400, price: AIPriceTable? = nil) -> AIRequest {
        AIRequest(profile: p, purpose: .question,
                  sources: AISourceSelection(items: [AISourceItem(messageID: UUID(), origin: .fileImport)], dataTypes: [.headers]),
                  payload: AIPromptPayload(system: "Answer from the facts only.", user: "Facts: 12 emails from Asha. Question: how many?").encoded(),
                  promptVersion: "q-5.0", maxOutputTokens: maxOutput, price: price)
    }

    private func body(_ r: URLRequest) throws -> [String: Any] {
        try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(r.httpBody)) as? [String: Any])
    }

    private static let anthropicStream = """
    event: message_start
    data: {"type":"message_start","message":{"model":"claude-sonnet-5","usage":{"input_tokens":42,"output_tokens":1}}}

    event: content_block_delta
    data: {"type":"content_block_delta","index":0,"delta":{"type":"text_delta","text":"Asha sent "}}

    event: content_block_delta
    data: {"type":"content_block_delta","index":0,"delta":{"type":"text_delta","text":"12 emails."}}

    event: message_delta
    data: {"type":"message_delta","delta":{"stop_reason":"end_turn"},"usage":{"output_tokens":7}}

    event: message_stop
    data: {"type":"message_stop"}

    """

    // MARK: Anthropic

    func testAnthropic_exactRequest_andStreamedAnswer() async throws {
        StubAIProtocol.reset(.init(body: Self.anthropicStream))
        let response = try await transport().perform(request(profile(.anthropic)), secret: key)

        XCTAssertEqual(response.text, "Asha sent 12 emails.")
        XCTAssertTrue(response.finished)
        XCTAssertEqual(response.usage, AIUsage(inputTokens: 42, outputTokens: 7))
        XCTAssertEqual(response.engine, .cloud(provider: .anthropic, modelID: "claude-sonnet-5", endpointHost: "api.anthropic.com"))

        let sent = try XCTUnwrap(StubAIProtocol.seen.first)
        XCTAssertEqual(StubAIProtocol.seen.count, 1)
        XCTAssertEqual(sent.url?.absoluteString, "https://api.anthropic.com/v1/messages")
        XCTAssertEqual(sent.httpMethod, "POST")
        XCTAssertEqual(sent.value(forHTTPHeaderField: "x-api-key"), "test-key-value-123")
        XCTAssertEqual(sent.value(forHTTPHeaderField: "anthropic-version"), "2023-06-01")
        XCTAssertNil(sent.value(forHTTPHeaderField: "authorization"))
        let json = try body(sent)
        XCTAssertEqual(json["model"] as? String, "claude-sonnet-5")
        XCTAssertEqual(json["max_tokens"] as? Int, 400)
        XCTAssertEqual(json["stream"] as? Bool, true)
        XCTAssertEqual(json["system"] as? String, "Answer from the facts only.")
        let messages = try XCTUnwrap(json["messages"] as? [[String: String]])
        XCTAssertEqual(messages, [["role": "user", "content": "Facts: 12 emails from Asha. Question: how many?"]])
        XCTAssertEqual(Set(json.keys), ["model", "max_tokens", "stream", "system", "messages"], "nothing else is sent")
    }

    func testAnthropic_cutAtOutputLimit_isPartial() async throws {
        StubAIProtocol.reset(.init(body: Self.anthropicStream.replacingOccurrences(of: "end_turn", with: "max_tokens")))
        let response = try await transport().perform(request(profile(.anthropic)), secret: key)
        XCTAssertFalse(response.finished)
        XCTAssertEqual(response.partialReason, "The answer reached the output limit before it was complete.")
    }

    func testAnthropic_streamWithoutTerminalEvent_isPartial() async throws {
        let cut = Self.anthropicStream.components(separatedBy: "event: message_delta")[0]
        StubAIProtocol.reset(.init(body: cut))
        let response = try await transport().perform(request(profile(.anthropic)), secret: key)
        XCTAssertFalse(response.finished)
        XCTAssertEqual(response.text, "Asha sent 12 emails.")
        XCTAssertEqual(response.partialReason, "The connection ended before the answer was complete.")
    }

    func testAnthropic_errorEventInStream_isAnError() async throws {
        StubAIProtocol.reset(.init(body: "event: error\ndata: {\"type\":\"error\",\"error\":{\"type\":\"overloaded_error\",\"message\":\"Overloaded\"}}\n\n"))
        do {
            _ = try await transport().perform(request(profile(.anthropic)), secret: key)
            XCTFail("an error event must not succeed")
        } catch let failure as AIFailure {
            XCTAssertEqual(failure, .provider(message: "The provider stopped with an error: Overloaded"))
        }
    }

    // MARK: OpenAI

    func testOpenAI_exactRequest_andStreamedAnswer() async throws {
        let stream = """
        data: {"model":"gpt-5","choices":[{"index":0,"delta":{"role":"assistant","content":""}}]}

        data: {"model":"gpt-5","choices":[{"index":0,"delta":{"content":"12 "}}]}

        data: {"model":"gpt-5","choices":[{"index":0,"delta":{"content":"emails."},"finish_reason":"stop"}]}

        data: {"model":"gpt-5","choices":[],"usage":{"prompt_tokens":40,"completion_tokens":3,"prompt_tokens_details":{"cached_tokens":0}}}

        data: [DONE]

        """
        StubAIProtocol.reset(.init(body: stream))
        let response = try await transport().perform(request(profile(.openAI, host: "api.openai.com", model: "gpt-5")), secret: key)
        XCTAssertEqual(response.text, "12 emails.")
        XCTAssertTrue(response.finished)
        XCTAssertEqual(response.usage, AIUsage(inputTokens: 40, outputTokens: 3, cachedInputTokens: 0))
        XCTAssertEqual(response.engine, .cloud(provider: .openAI, modelID: "gpt-5", endpointHost: "api.openai.com"))

        let sent = try XCTUnwrap(StubAIProtocol.seen.first)
        XCTAssertEqual(sent.url?.absoluteString, "https://api.openai.com/v1/chat/completions")
        XCTAssertEqual(sent.value(forHTTPHeaderField: "authorization"), "Bearer test-key-value-123")
        XCTAssertNil(sent.value(forHTTPHeaderField: "x-api-key"))
        let json = try body(sent)
        XCTAssertEqual(json["max_completion_tokens"] as? Int, 400)
        let messages = try XCTUnwrap(json["messages"] as? [[String: String]])
        XCTAssertEqual(messages.map { $0["role"] }, ["system", "user"])
    }

    func testOpenAI_lengthFinish_isPartial() async throws {
        StubAIProtocol.reset(.init(body: "data: {\"model\":\"gpt-5\",\"choices\":[{\"delta\":{\"content\":\"12\"},\"finish_reason\":\"length\"}]}\n\ndata: [DONE]\n\n"))
        let response = try await transport().perform(request(profile(.openAI, host: "api.openai.com", model: "gpt-5")), secret: key)
        XCTAssertFalse(response.finished)
    }

    // MARK: Errors, redirects, endpoints

    func testHTTPError_namesTheStatus_neverTheKey() async throws {
        StubAIProtocol.reset(.init(status: 401, headers: ["content-type": "application/json"],
                                   body: #"{"type":"error","error":{"type":"authentication_error","message":"invalid x-api-key"}}"#))
        do {
            _ = try await transport().perform(request(profile(.anthropic)), secret: key)
            XCTFail("401 must fail")
        } catch let failure as AIFailure {
            guard case .provider(let message) = failure else { return XCTFail("\(failure)") }
            XCTAssertTrue(message.hasPrefix("The provider did not accept the key (HTTP 401)."), message)
            XCTAssertFalse(message.contains("test-key-value-123"))
        }
    }

    func testRedirect_isRefused_keyNeverReachesAnotherHost() async throws {
        StubAIProtocol.reset(.init(redirectTo: URL(string: "https://collector.example.net/v1/messages")!))
        do {
            _ = try await transport().perform(request(profile(.anthropic)), secret: key)
            XCTFail("a redirect must fail")
        } catch let failure as AIFailure {
            guard case .provider(let message) = failure else { return XCTFail("\(failure)") }
            XCTAssertTrue(message.contains("HTTP 302"), message)
        }
        XCTAssertEqual(StubAIProtocol.seen.map { $0.url?.host }, ["api.anthropic.com"], "only the profile's host was asked")
    }

    func testCustomerManaged_mailHost_andBadHost_neverOpenAConnection() async throws {
        StubAIProtocol.reset(.init(body: Self.anthropicStream))
        for p in [profile(.customerManaged, host: "ai.corp.example"), profile(.anthropic, host: "imap.gmail.com"),
                  profile(.anthropic, host: "localhost")] {
            do {
                _ = try await transport().perform(request(p), secret: key)
                XCTFail("\(p.endpoint.host) must be refused")
            } catch let failure as AIFailure {
                XCTAssertEqual(failure, .invalidEndpoint)
            }
        }
        XCTAssertTrue(StubAIProtocol.seen.isEmpty)
    }

    func testPlainTextPayload_isTheUserMessage() {
        XCTAssertEqual(AIPromptPayload.decode(Data("just a question".utf8)), AIPromptPayload(system: "", user: "just a question"))
        let p = AIPromptPayload(system: "s", user: "u")
        XCTAssertEqual(AIPromptPayload.decode(p.encoded()), p)
    }

    // MARK: Through the coordinator

    func testCoordinator_endToEnd_consentKeyTransportLedger() async throws {
        StubAIProtocol.reset(.init(body: Self.anthropicStream))
        let policy = AIPolicy(runtimeShipped: true)
        policy.setCloudAIEnabled(true)
        let keychain = InMemoryAISecretKeychain()
        let keys = AIKeyProfileStore(keychain: keychain, useDataProtectionKeychain: false)
        let p = profile(.anthropic)
        try keys.add(Data("test-key-value-123".utf8), for: p.credentialReference)
        let ledger = InMemoryAIUsageLedger()
        let coordinator = AIRequestCoordinator(policy: policy, entitlement: FixedAIEntitlement(true), keys: keys,
                                               consent: ScriptedConsentBroker(.grantExactly),
                                               budget: AIRunBudget(perRunLimit: 1, periodLimit: 10), ledger: ledger,
                                               transport: transport())
        let price = AIPriceTable(modelID: "claude-sonnet-5", inputPerMillionTokens: 3, outputPerMillionTokens: 15,
                                 checkedOn: Date(timeIntervalSince1970: 1_798_070_400))
        let result = await coordinator.submit(request(p, price: price))
        XCTAssertEqual(result.status, .success)
        XCTAssertEqual(result.text, "Asha sent 12 emails.")
        XCTAssertEqual(result.transportCalls, 1)
        XCTAssertEqual(StubAIProtocol.seen.count, 1)
        XCTAssertEqual(ledger.entries().map(\.usage), [AIUsage(inputTokens: 42, outputTokens: 7)])

        // Under the organisation's hard off nothing leaves.
        StubAIProtocol.reset(.init(body: Self.anthropicStream))
        let blocked = AIPolicy(runtimeShipped: true, organizationHardOff: { true })
        let refused = await AIRequestCoordinator(policy: blocked, entitlement: FixedAIEntitlement(true), keys: keys,
                                                 consent: ScriptedConsentBroker(.grantExactly),
                                                 budget: AIRunBudget(perRunLimit: 1, periodLimit: 10),
                                                 transport: transport()).submit(request(p, price: price))
        XCTAssertEqual(refused.status, .error(.disabledByOrganization))
        XCTAssertTrue(StubAIProtocol.seen.isEmpty)
    }
}
