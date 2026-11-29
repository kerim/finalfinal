//
//  AutoBackupService.swift
//  final final
//
//  Service for automatic backup creation based on idle time and lifecycle events.
//

import Foundation

/// Service for creating automatic backups based on idle time and lifecycle events.
/// Triggers auto-backup after 60 seconds of inactivity following changes,
/// with a minimum 5-minute interval between backups.
@MainActor
@Observable
final class AutoBackupService {

    /// Minimum time between auto-backups (5 minutes)
    private let minimumBackupInterval: TimeInterval = 5 * 60

    /// Idle time before triggering auto-backup (60 seconds)
    private let idleTimeout: TimeInterval = 60

    /// Whether there are unsaved changes since last backup
    private(set) var hasUnsavedChanges: Bool = false

    /// Timestamp of last auto-backup
    private var lastBackupTime: Date?

    /// Timer for idle detection
    private var idleTask: Task<Void, Never>?

    /// The snapshot service (set when project is opened)
    private var snapshotService: SnapshotService?

    /// Database and project info (for recreating service if needed)
    private weak var database: ProjectDatabase?
    private var projectId: String?

    /// Live editor state, used to flush fresh WebView content before an idle-timeout
    /// auto-backup reads the block table. Weak: this service doesn't own the editor's lifecycle.
    weak var editorState: EditorViewState?

    /// §4.3: "Auto-backup skipped or failed" -> persistent warning toast. Not `private` so
    /// tests can point this at an isolated `ToastCenter()` instead of racing `.shared`.
    var toastCenter: ToastCenter = .shared

    /// The id of the warning toast currently shown for THIS project's backup failures, if any --
    /// lets `clearBackupFailureToast()` retract only its own toast, never an unrelated one that
    /// has since taken the slot.
    private var backupWarningToastId: UUID?

    // MARK: - Configuration

    /// Configure the service for a specific project
    func configure(database: ProjectDatabase, projectId: String) {
        self.database = database
        self.projectId = projectId
        self.snapshotService = SnapshotService(database: database, projectId: projectId)
        self.lastBackupTime = nil
        self.hasUnsavedChanges = false
        cancelIdleTimer()

        // Startup sweep (plan §4.4/§9, Phase 5): previously the only `pruneAutoBackups()` call
        // site was the 60s idle-timeout path below, so a project opened and closed within that
        // window (or opened right after a relaunch) could go arbitrarily long without a prune
        // pass. `SnapshotService`'s undo-point pin set is in-memory and always starts EMPTY on
        // a fresh launch (see `pinUndoPointSnapshot`'s doc comment) -- so there is no separate
        // "orphaned row" concept to detect or delete here: every undo-point snapshot a PRIOR
        // session pinned is, by definition, unpinned the moment this process starts, and this
        // ordinary `pruneAutoBackups()` call already treats it exactly like any other
        // auto-backup on its usual Time-Machine-style schedule. Best-effort (`try?`, matching
        // the idle-timeout call site) -- a failed prune here isn't worth surfacing to the user
        // on project open, and the idle-timeout path will retry later anyway.
        try? snapshotService?.pruneAutoBackups()
    }

    /// Reset when project is closed
    func reset() {
        cancelIdleTimer()
        snapshotService = nil
        database = nil
        projectId = nil
        hasUnsavedChanges = false
        lastBackupTime = nil
        // Closing/switching a project retracts its own warning -- an "Open Diagnostics" button
        // pointing at a no-longer-open project would be confusing.
        clearBackupFailureToast()
    }

    // MARK: - Content Change Tracking

    /// Called when content changes in the editor
    /// Starts/restarts the idle timer for auto-backup
    func contentDidChange() {
        hasUnsavedChanges = true
        restartIdleTimer()
    }

    /// Called when content is saved manually
    /// Resets the unsaved changes flag
    func contentDidSave() {
        hasUnsavedChanges = false
        cancelIdleTimer()
    }

    // MARK: - Lifecycle Events

    /// Called when project is about to close
    /// Creates auto-backup if there are unsaved changes
    func projectWillClose() async {
        await createBackupIfNeeded(reason: "project close")
    }

    /// Called when app is about to quit
    /// Creates auto-backup if there are unsaved changes
    func appWillQuit() async {
        await createBackupIfNeeded(reason: "app quit")
    }

    /// Called when switching to another project
    /// Creates auto-backup if there are unsaved changes
    func projectWillSwitch() async {
        await createBackupIfNeeded(reason: "project switch")
    }

    // MARK: - Backup Creation
    // `createBackupIfNeeded`/`createAutoBackup` are `internal` (not `private`) so tests can
    // drive the idle-timeout path directly, matching `SnapshotService`'s create methods.

    /// Create a backup if conditions are met.
    /// - Parameter needsLiveFlush: When true (the idle-timeout path only), flushes fresh
    ///   WebView content into the block table before snapshotting -- see
    ///   `EditorViewState.flushLiveContentToDatabase(currentContent:)`. Placed after the
    ///   guards below so an idle timeout with nothing to back up doesn't pay a gratuitous
    ///   WebView round-trip. The lifecycle callers (close/quit/switch) default this to
    ///   false because each already has an equivalent flush upstream in its own caller.
    ///
    /// - Parameter uiTestSeamFiring: true only for the ONE firing of the UI-test idle seam (`TestMode.uiTestingAutoBackupIdleSeconds`,
    ///   which is nil outside a UI test and spent after one firing): it skips the "no unsaved changes" and the minimum-interval checks,
    ///   because a test project that was seeded and backed up a moment ago would otherwise make the seam's firing a no-op and the
    ///   flush it exists to provoke would never run. The idle timer is only armed by a content change, so the content did change.
    func createBackupIfNeeded(reason: String, needsLiveFlush: Bool = false, uiTestSeamFiring: Bool = false) async {
        guard hasUnsavedChanges || uiTestSeamFiring else {
            DebugLog.log(.backup, "[AutoBackupService] No unsaved changes, skipping backup on \(reason)")
            return
        }

        guard canCreateBackup() || uiTestSeamFiring else {
            DebugLog.log(.backup, "[AutoBackupService] Too soon since last backup, skipping on \(reason)")
            return
        }

        await createAutoBackup(reason: reason, needsLiveFlush: needsLiveFlush)
    }

    /// Check if enough time has passed since last backup
    private func canCreateBackup() -> Bool {
        guard let lastBackup = lastBackupTime else { return true }
        return Date().timeIntervalSince(lastBackup) >= minimumBackupInterval
    }

    /// Actually create the auto-backup
    func createAutoBackup(reason: String, needsLiveFlush: Bool = false) async {
        guard let service = snapshotService else {
            // A STATE condition (no project configured, e.g. between projects or in an
            // unconfigured/test instance), not a write failure -- the persistent "Couldn't
            // save an automatic version" warning belongs only to a genuine write failure,
            // handled in the `catch` block below.
            DebugLog.log(.backup, "[AutoBackupService] No snapshot service configured")
            return
        }

        if needsLiveFlush, !TestMode.uiTestingAutoBackupNoLiveFlush, let editorState {
            // Feedback round 3 (A3, the doubled book): a switch or zoom is running, or one started while the page was read: the idle
            // backup skips this tick and tries again after the next idle wait (it never writes a read it cannot place).
            let busy = editorState.liveSaveMustWait
            if busy { editorState.noteLiveSaveRefused(caller: .idleBackup, readLength: nil, reason: "a switch or zoom is running") }
            let wrote = busy
                ? false
                : await editorState.flushLiveContentToDatabase(caller: .idleBackup) { await editorState.liveSaveRead() }
            if !wrote {
                DebugLog.log(.backup, "[AutoBackupService] Skipped this tick (\(reason)): the live save was refused; trying again later")
                restartIdleTimer()
                return
            }
        }

        do {
            if let snapshot = try service.createAutoSnapshot() {
                DebugLog.log(.backup, "[AutoBackupService] Created auto-backup on \(reason): \(snapshot.id)")
            } else {
                DebugLog.log(.backup, "[AutoBackupService] Skipped auto-backup on \(reason): content unchanged")
            }
            // Update state regardless — content is genuinely unchanged or saved
            lastBackupTime = Date()
            hasUnsavedChanges = false
            clearBackupFailureToast()
        } catch {
            DebugLog.log(.backup, "[AutoBackupService] Failed to create auto-backup: \(error)")
            showBackupFailureToast()
        }
    }

    /// Shows (or re-shows) the persistent auto-backup-failed warning toast. Not gated on
    /// `backupWarningToastId == nil`: `ToastCenter` holds one toast slot and cannot restore one
    /// evicted by a later, unrelated warning, so re-showing on every failed attempt makes an
    /// eviction self-heal at the next auto-backup attempt instead of silently staying gone.
    private func showBackupFailureToast() {
        let toast = ToastFactory.autoBackupFailed()
        toastCenter.show(toast)
        backupWarningToastId = toast.id
    }

    /// Retracts this service's own backup-failure warning, if it's still the one showing --
    /// `ToastCenter.dismissIfCurrent(id:)` is a no-op if some other toast has since taken the
    /// slot.
    private func clearBackupFailureToast() {
        guard let id = backupWarningToastId else { return }
        backupWarningToastId = nil
        toastCenter.dismissIfCurrent(id: id)
    }

    /// Start or restart the idle timer
    private func restartIdleTimer() {
        cancelIdleTimer()

        // UI-test-only (slice 2b, verdict-v3 T2): the first idle timer of a launch can be shortened, once, and that one firing skips the
        // "no unsaved changes" and minimum-interval checks (`createBackupIfNeeded(uiTestSeamFiring:)`). Nil in a normal run.
        let seamSeconds = TestMode.uiTestingAutoBackupIdleSeconds
        idleTask = Task {
            do {
                try await Task.sleep(for: .seconds(seamSeconds ?? idleTimeout))
                guard !Task.isCancelled else { return }
                if seamSeconds != nil { TestMode.consumeAutoBackupIdleSeam() }
                await createBackupIfNeeded(reason: "idle timeout", needsLiveFlush: true, uiTestSeamFiring: seamSeconds != nil)
                // Prune old backups only on idle path to avoid slowing project switch/quit
                try? snapshotService?.pruneAutoBackups()
            } catch {
                // Task was cancelled, which is expected
            }
        }
    }

    /// Cancel the idle timer
    private func cancelIdleTimer() {
        idleTask?.cancel()
        idleTask = nil
    }
}
