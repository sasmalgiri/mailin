//
//  AIPromptPayload.swift
//  ArchiveCore — AIScaffold
//
//  5.0 C-02: the shape of `AIRequest.payload` — the exact words that leave the
//  device, shown in the consent sheet before anything is sent. A transport
//  wraps them in its provider's request format and adds nothing else from the
//  archive. A payload that is not this JSON is read as the user text alone
//  (the scaffold's earlier plain-text payloads).
//

import Foundation

public struct AIPromptPayload: Sendable, Equatable, Codable {
    /// Instructions to the model (how to answer), not archive content.
    public let system: String
    /// The question plus the facts computed on the device and any quoted
    /// passages, each with its source.
    public let user: String

    public init(system: String, user: String) {
        self.system = system
        self.user = user
    }

    public func encoded() -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return (try? encoder.encode(self)) ?? Data()
    }

    public static func decode(_ data: Data) -> AIPromptPayload {
        if let payload = try? JSONDecoder().decode(AIPromptPayload.self, from: data) { return payload }
        return AIPromptPayload(system: "", user: String(decoding: data, as: UTF8.self))
    }
}
