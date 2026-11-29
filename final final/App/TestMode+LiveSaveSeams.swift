//
//  TestMode+LiveSaveSeams.swift
//  final final
//
//  Feedback round 4b (break-zoom-notes, t-d75f855f): the two UI-test seams of the zoomed live save's e2e tests (E1, E2 in the scratch
//  file). Both return at once in every normal launch.
//

import Foundation

extension TestMode {
    /// UI-test-only (e2e E1): with `FF_UI_TESTING_AUTOBACKUP_ARM_AT_ZOOM=1` the idle seam (`uiTestingAutoBackupIdleSeconds`) is armed at a
    /// user zoom in too (`performUserZoomIn`), so a test can have the idle backup run while it types in a zoom. A no-op otherwise.
    @MainActor
    static func armAutoBackupIdleSeamAtZoomIn() {
        guard isUITesting, ProcessInfo.processInfo.environment["FF_UI_TESTING_AUTOBACKUP_ARM_AT_ZOOM"] == "1" else { return }
        armAutoBackupIdleSeamAfterStructuralClick()
    }

    /// UI-test-only (round 4d, e2e E5): `FF_UI_TESTING_REPORTS_WAIT_FOR_READ_MS=<n>` keeps the Rich Text page's ordinary block reports back
    /// until its first whole-write read and then `n` ms more (`window.__FF_REPORTS__.waitForReadMs`, report-outbox.ts), so a Return's report
    /// is still unposted when a live save reads the page: the window in which it used to be applied again after the write. The read's
    /// own post (`flushReportsNow`) is not held by it. Nil in every normal launch.
    static var uiTestingReportsWaitForReadMs: Int? {
        guard isUITesting, let raw = ProcessInfo.processInfo.environment["FF_UI_TESTING_REPORTS_WAIT_FOR_READ_MS"],
              let value = Int(raw), value >= 0 else { return nil }
        return value
    }

    /// Whether `holdLiveSaveBetweenReadAndWrite` has held a live save in this launch (it holds one only).
    @MainActor private static var liveSaveHoldGranted = false

    /// UI-test-only (e2e E1, E2): `FF_UI_TESTING_LIVE_SAVE_HOLD_MS=<n>` together with `FF_UI_TESTING_LIVE_SAVE_HOLD_CALLER=<caller>` (a
    /// `LiveSaveCaller` raw value, "idle backup" or "Save Version") makes the first live save of that caller in this launch wait `n`
    /// milliseconds between its page read and its write (`flushLiveContentToDatabase`), so a real-app test can type in the window where the
    /// typing used to be lost. Persists `[LiveSaveHold] start` and `[LiveSaveHold] end`. True when it held.
    ///
    /// Round 4c (fb4c-diag-E1.md, item D): the sleep is cancellable on purpose. The idle backup runs inside its idle task, and the first
    /// key typed during the hold restarts the idle timer (`AutoBackupService.contentDidChange`), which cancels that task: the hold then
    /// ends at once and the write, the push and whatever follows land while the keys are still arriving, which is the real app's shape
    /// (there is no hold there, and nothing suspends between the read and the write). E1 keeps this. A Save Version hold (E2) is not on
    /// that task and runs its full length.
    @MainActor
    @discardableResult
    static func holdLiveSaveBetweenReadAndWrite(caller: String) async -> Bool {
        let environment = ProcessInfo.processInfo.environment
        guard isUITesting, !liveSaveHoldGranted, environment["FF_UI_TESTING_LIVE_SAVE_HOLD_CALLER"] == caller,
              let raw = environment["FF_UI_TESTING_LIVE_SAVE_HOLD_MS"], let milliseconds = Int(raw), milliseconds > 0 else { return false }
        liveSaveHoldGranted = true
        DebugLog.alwaysPersisted("[LiveSaveHold] start caller=\(caller) for \(milliseconds) ms")
        try? await Task.sleep(for: .milliseconds(milliseconds))
        DebugLog.alwaysPersisted("[LiveSaveHold] end caller=\(caller)")
        return true
    }
}
