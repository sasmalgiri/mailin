//
//  PSTStreamMemoryTests.swift
//  ArchiveCoreTests
//
//  OPEN-02, engine only (5.0 release check, 2026-12-24): the app test
//  `V2CutoverTests.testOPEN02_pstStreams…` measures the process-wide heap
//  inside the app test host, so anything the host app does at launch counts
//  too. This is the same stream, the same fixture and the same limits with no
//  app around it, so a failure here is the reader's and a pass here with the
//  app test red points at the host.
//

import Darwin
import XCTest
@testable import ArchiveCore

final class PSTStreamMemoryTests: XCTestCase {

    private static func liveHeapBytes() -> Int {
        var stats = malloc_statistics_t()
        malloc_zone_statistics(nil, &stats)
        return Int(stats.size_in_use)
    }

    func testOPEN02_pstStreamHoldsOneBatch_engineOnly() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("mailin-open02-engine-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        let url = root.appendingPathComponent("hundred-megabytes.pst")

        let n = 2_000
        let body = String(repeating: "Streaming body text for the open-archive test. ", count: 1_100)
        let writer = try PSTSpecWriter(url: url)
        let inbox = writer.appendFolder(name: "Inbox")
        for i in 0..<n {
            let month = 1 + (i / 28) % 12, day = 1 + (i % 28)
            let e = MBOXParser.RawEmail(
                headers: ["Message-ID": "<engine-\(i)@test>", "Subject": "Stream \(i)",
                          "From": "sender\(i % 7)@example.com", "To": "me@example.com",
                          "Date": String(format: "Wed, %02d Mar 2023 12:00:00 +0000", day)],
                rawSource: "raw \(i)", messageType: "received", attachments: [],
                timestamp: String(format: "2023-%02d-%02dT12:00:00Z", month, day),
                domains: ["example.com"], plainBody: body + "\nTail \(i)", htmlBody: "")
            try writer.append(email: e, folder: inbox)
        }
        XCTAssertEqual(try writer.finalize(), n)
        let fileSize = try XCTUnwrap(FileManager.default.attributesOfItem(atPath: url.path)[.size] as? Int)

        let wasStreaming = StreamingParserPolicy.binaryStreaming
        defer { StreamingParserPolicy.binaryStreaming = wasStreaming }
        StreamingParserPolicy.binaryStreaming = true

        let liveBefore = Self.liveHeapBytes()
        var live: [Int] = []
        var total = 0
        let report = try await ParserFactory.parseStreamingCallback(
            fileURL: url, senderEmail: "", batchSize: 100, materializeAttachments: false
        ) { batch in
            total += batch.count
            live.append(Self.liveHeapBytes() - liveBefore)
        }
        XCTAssertEqual(report.totalMessages, n)
        XCTAssertEqual(total, n)
        let curve = "live heap MB per batch \(live.map { $0 / 1_048_576 }), file \(fileSize / 1_048_576) MB"
        print("OPEN02-engine:", curve)
        XCTAssertLessThan(live.max() ?? 0, fileSize / 2, "the stream held half the file: \(curve)")
        let settled = 4
        XCTAssertLessThan((live[settled...].max() ?? 0) - live[settled], fileSize / max(1, live.count),
                          "the live heap kept growing after batch 5: \(curve)")
    }
}
