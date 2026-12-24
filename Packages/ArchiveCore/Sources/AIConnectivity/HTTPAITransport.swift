//
//  HTTPAITransport.swift
//  AIConnectivity
//
//  5.0 C-02: the one place AI requests leave the device. Everything before it
//  (entitlement, the AI policy and the organisation's hard off, source
//  eligibility, consent on the frozen request, budget, the Keychain read)
//  runs in `AIRequestCoordinator`; this type only talks HTTPS to the frozen
//  request's own endpoint host and parses the streamed answer.
//
//  Rules:
//   - One destination: https://<profile endpoint host>. Redirects are refused,
//     so a key is never sent to another host.
//   - The body is the provider's request format around `AIPromptPayload` —
//     nothing else from the archive.
//   - An ephemeral session: no cookies, no URL cache, no credential storage.
//   - A stream without its terminal event is partial, never success; an
//     answer cut at the output limit is partial too.
//   - The key is in a header only; it never appears in an error, a log or a
//     result.
//

import ArchiveCore
import Foundation

public final class HTTPAITransport: NSObject, AITransport, @unchecked Sendable {
    private let session: URLSession

    /// Tests pass a configuration with a stub `URLProtocol`.
    public init(configuration: URLSessionConfiguration = .ephemeral) {
        let config = configuration
        config.httpCookieStorage = nil
        config.urlCache = nil
        config.urlCredentialStorage = nil
        config.httpShouldSetCookies = false
        config.timeoutIntervalForRequest = 120
        session = URLSession(configuration: config)
        super.init()
    }

    public var isAvailable: Bool { true }

    public func perform(_ request: AIRequest, secret: AISecret) async throws -> AITransportResponse {
        let urlRequest = try Self.makeURLRequest(request, secret: secret)
        let bytes: URLSession.AsyncBytes
        let response: URLResponse
        do {
            (bytes, response) = try await session.bytes(for: urlRequest, delegate: RedirectRefusal())
        } catch {
            throw Self.mapped(error)
        }
        guard let http = response as? HTTPURLResponse else {
            throw AIFailure.provider(message: "The provider sent no HTTP answer.")
        }
        guard (200..<300).contains(http.statusCode) else {
            var body = Data()
            do {
                for try await byte in bytes {
                    body.append(byte)
                    if body.count >= 16_384 { break }  // enough for the provider's error message
                }
            } catch { throw Self.mapped(error) }
            throw AIFailure.provider(message: Self.errorMessage(status: http.statusCode, body: body))
        }

        var parser = AIStreamParser(provider: request.profile.provider)
        do {
            for try await line in bytes.lines {
                try Task.checkCancellation()
                try parser.consume(line: line)
                if parser.isDone { break }
            }
        } catch {
            throw Self.mapped(error)
        }
        return parser.response(requestedModel: request.profile.modelID, host: request.profile.endpoint.host)
    }

    // MARK: - Request

    static func makeURLRequest(_ request: AIRequest, secret: AISecret) throws -> URLRequest {
        let profile = request.profile
        guard AIPolicy.isPlausibleHost(profile.endpoint.host), !AIPolicy.isMailHost(profile.endpoint.host) else {
            throw AIFailure.invalidEndpoint
        }
        let payload = AIPromptPayload.decode(request.payload)
        let key = String(decoding: secret.bytes, as: UTF8.self)
        var components = URLComponents()
        components.scheme = "https"
        components.host = profile.endpoint.host

        var body: [String: Any]
        var headers: [String: String] = ["content-type": "application/json", "accept": "text/event-stream"]
        switch profile.provider {
        case .anthropic:
            components.path = "/v1/messages"
            headers["x-api-key"] = key
            headers["anthropic-version"] = "2023-06-01"
            body = ["model": profile.modelID,
                    "max_tokens": request.maxOutputTokens,
                    "stream": true,
                    "messages": [["role": "user", "content": payload.user]]]
            if !payload.system.isEmpty { body["system"] = payload.system }
        case .openAI:
            components.path = "/v1/chat/completions"
            headers["authorization"] = "Bearer " + key
            var messages: [[String: String]] = []
            if !payload.system.isEmpty { messages.append(["role": "system", "content": payload.system]) }
            messages.append(["role": "user", "content": payload.user])
            body = ["model": profile.modelID,
                    "max_completion_tokens": request.maxOutputTokens,
                    "stream": true,
                    "stream_options": ["include_usage": true],
                    "messages": messages]
        case .customerManaged:
            // Not compatible by default (§13.2): no customer endpoint format ships in 5.0.
            throw AIFailure.invalidEndpoint
        }
        guard let url = components.url else { throw AIFailure.invalidEndpoint }
        var urlRequest = URLRequest(url: url)
        urlRequest.httpMethod = "POST"
        for (name, value) in headers { urlRequest.setValue(value, forHTTPHeaderField: name) }
        urlRequest.httpBody = try JSONSerialization.data(withJSONObject: body, options: [.sortedKeys])
        urlRequest.cachePolicy = .reloadIgnoringLocalAndRemoteCacheData
        return urlRequest
    }

    // MARK: - Errors

    static func errorMessage(status: Int, body: Data) -> String {
        var detail = ""
        if let json = try? JSONSerialization.jsonObject(with: body) as? [String: Any],
           let error = json["error"] as? [String: Any], let message = error["message"] as? String {
            detail = String(message.prefix(300))
        }
        let lead: String
        switch status {
        case 401, 403: lead = "The provider did not accept the key (HTTP \(status))."
        case 404: lead = "The provider does not offer this model at this address (HTTP 404)."
        case 429: lead = "The provider's rate or spending limit was reached (HTTP 429)."
        case 500...599: lead = "The provider had a problem (HTTP \(status))."
        default: lead = "The provider refused the request (HTTP \(status))."
        }
        return detail.isEmpty ? lead : lead + " " + detail
    }

    static func mapped(_ error: Error) -> Error {
        if error is CancellationError { return CancellationError() }
        if let failure = error as? AIFailure { return failure }
        if let url = error as? URLError {
            if url.code == .cancelled { return CancellationError() }
            return AIFailure.provider(message: "The connection failed (\(url.code.rawValue)).")
        }
        return AIFailure.provider(message: "The connection failed.")
    }
}

/// Refuses every redirect: the task then ends with the 3xx answer, which is an error.
private final class RedirectRefusal: NSObject, URLSessionTaskDelegate {
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest) async -> URLRequest? {
        nil
    }
}

// MARK: - Stream parsing

/// Server-sent events from the Anthropic Messages API and the OpenAI Chat
/// Completions API, line by line. Only `data:` lines carry content.
struct AIStreamParser {
    let provider: AIProviderKind
    private(set) var text = ""
    private(set) var model: String?
    private(set) var inputTokens: Int?
    private(set) var outputTokens: Int?
    private(set) var cachedInputTokens: Int?
    private(set) var stopReason: String?
    private(set) var isDone = false

    init(provider: AIProviderKind) { self.provider = provider }

    mutating func consume(line: String) throws {
        guard line.hasPrefix("data:") else { return }
        let data = line.dropFirst(5).trimmingCharacters(in: .whitespaces)
        if data == "[DONE]" { isDone = true; return }
        guard let json = try? JSONSerialization.jsonObject(with: Data(data.utf8)) as? [String: Any] else { return }
        switch provider {
        case .anthropic: try consumeAnthropic(json)
        case .openAI: try consumeOpenAI(json)
        case .customerManaged: return
        }
    }

    private mutating func consumeAnthropic(_ json: [String: Any]) throws {
        switch json["type"] as? String {
        case "message_start":
            let message = json["message"] as? [String: Any]
            model = message?["model"] as? String ?? model
            if let usage = message?["usage"] as? [String: Any] {
                inputTokens = usage["input_tokens"] as? Int
                cachedInputTokens = usage["cache_read_input_tokens"] as? Int
                outputTokens = usage["output_tokens"] as? Int
            }
        case "content_block_delta":
            if let delta = json["delta"] as? [String: Any], delta["type"] as? String == "text_delta",
               let piece = delta["text"] as? String {
                text += piece
            }
        case "message_delta":
            if let delta = json["delta"] as? [String: Any], let reason = delta["stop_reason"] as? String {
                stopReason = reason
            }
            if let usage = json["usage"] as? [String: Any], let out = usage["output_tokens"] as? Int {
                outputTokens = out
            }
        case "message_stop":
            isDone = true
        case "error":
            let error = json["error"] as? [String: Any]
            throw AIFailure.provider(message: "The provider stopped with an error: "
                                     + String((error?["message"] as? String ?? "unknown").prefix(300)))
        default:
            return
        }
    }

    private mutating func consumeOpenAI(_ json: [String: Any]) throws {
        if let error = json["error"] as? [String: Any] {
            throw AIFailure.provider(message: "The provider stopped with an error: "
                                     + String((error["message"] as? String ?? "unknown").prefix(300)))
        }
        model = json["model"] as? String ?? model
        if let choice = (json["choices"] as? [[String: Any]])?.first {
            if let delta = choice["delta"] as? [String: Any], let piece = delta["content"] as? String {
                text += piece
            }
            if let reason = choice["finish_reason"] as? String { stopReason = reason }
        }
        if let usage = json["usage"] as? [String: Any] {
            inputTokens = usage["prompt_tokens"] as? Int
            outputTokens = usage["completion_tokens"] as? Int
            cachedInputTokens = (usage["prompt_tokens_details"] as? [String: Any])?["cached_tokens"] as? Int
        }
    }

    func response(requestedModel: String, host: String) -> AITransportResponse {
        let usage: AIUsage? = (inputTokens == nil && outputTokens == nil)
            ? nil
            : AIUsage(inputTokens: inputTokens, outputTokens: outputTokens, cachedInputTokens: cachedInputTokens)
        let engine = AIEngineIdentity.cloud(provider: provider, modelID: model ?? requestedModel, endpointHost: host)
        let cutAtLimit = stopReason == "max_tokens" || stopReason == "length"
        let finished = isDone && stopReason != nil && !cutAtLimit
        let reason: String?
        if finished {
            reason = nil
        } else if cutAtLimit {
            reason = "The answer reached the output limit before it was complete."
        } else {
            reason = "The connection ended before the answer was complete."
        }
        return AITransportResponse(text: text, finished: finished, partialReason: reason, usage: usage, engine: engine)
    }
}
