//
//  RefusedReportAckTests.swift
//  final finalTests
//
//  Round 4c (break-zoom-notes, t-d75f855f; fb4c-diag-E1.md item C, fb4b-verdict.md second follow-up ruling): a report the writer refuses
//  whole for a stale write epoch (a whole-document write bumped the epoch between the report's writer turn and its apply) used to be
//  acknowledged like an applied one, so the page dropped it and never sent its inserts again: a Return typed during a live save lost its
//  paragraph. Now the acknowledgement says so (`refused: true` and the report's number) and the page puts the inserts back (web test
//  refused-report-requeue.test.ts). Swift owns the signal: the page cannot tell a refused report from an applied one whose
//  acknowledgement is late. On a real `BlockSyncService`, writer and database with the scripted page `ReportRig`:
//    S8  a refused report's acknowledgement carries `refused: true` and its number; an applied report's carries neither.
//

import Foundation
import Testing
@testable import final_final

/// The acknowledgement scripts the page was sent, as JSON objects.
@MainActor
private final class AckLog {
    var payloads: [[String: Any]] = []
}

@Suite("Round 4c: a report refused for a stale epoch is acknowledged as refused (fix C)", .serialized, .timeLimit(.minutes(1)))
@MainActor
struct RefusedReportAckTests {

    /// Every `ackReports` payload the intake sends from now on, the rig's own answers kept.
    private func recordAcks(_ rig: ReportRig) -> AckLog {
        let log = AckLog()
        let answer = rig.sync.testJSEvaluator
        rig.sync.testJSEvaluator = { script in
            if script.contains("ackReports("), let range = script.range(of: "ackReports("),
               let json = script[range.upperBound...].split(separator: ")").first,
               let object = try? JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: Any] {
                log.payloads.append(object)
            }
            return try await answer?(script)
        }
        return log
    }

    private func insert(after anchor: String, _ text: String) -> BlockChanges {
        BlockChanges(inserts: [BlockInsert(
            tempId: "temp-typed-in-the-save", blockType: "paragraph", textContent: text, markdownFragment: text,
            headingLevel: nil, afterBlockId: anchor)])
    }

    @Test("S8: a staleEpoch refusal's acknowledgement carries refused and the report's number; an applied report's carries neither")
    func refusedAcknowledgementSaysSo() async throws {
        let rig = try ReportRig()
        let acks = recordAcks(rig)
        let first = try #require(try rig.ids().first)

        // An applied report first: its acknowledgement is plain.
        rig.post(1, rig.update(first, "Alpha, typed."))
        #expect(try await rig.waitUntil { rig.decided() == 1 && !acks.payloads.isEmpty })
        let plain = try #require(acks.payloads.last)
        #expect(plain["refused"] == nil && plain["refusedReports"] == nil, "an applied report's acknowledgement says refused: \(plain)")

        // A Return typed during a live save: its report takes its writer turn, then the save's whole-document write bumps the epoch
        // before the report is applied.
        let hold = try rig.holdWriter()
        rig.post(2, insert(after: first, "A new paragraph."))
        _ = try rig.db.bumpBlockWriteEpoch(projectId: rig.pid)
        rig.release(hold)
        #expect(try await rig.waitUntil { rig.decided() == 2 && acks.payloads.contains { ($0["through"] as? Int) == 2 } })

        try #require(!(try rig.paragraphs().contains { $0.markdownFragment == "A new paragraph." }),
                     "set-up: the report was applied, not refused for its stale epoch")
        let refusedAck = try #require(acks.payloads.first { ($0["through"] as? Int) == 2 })
        #expect(refusedAck["refused"] as? Bool == true, "the refused report's acknowledgement does not say it was refused: \(refusedAck)")
        #expect(refusedAck["refusedReports"] as? [Int] == [2], "the acknowledgement does not name the refused report: \(refusedAck)")
        #expect(rig.sync.reportApplier.staleEpochRefusedCount == 1)
    }
}
