import XCTest
@testable import Muesli

/// Contracts for coalesced off-main history refreshes, stale-read suppression, and no-op stability.
@MainActor
final class HistoryRefreshTests: XCTestCase {
    private var directory: URL!

    override func setUpWithError() throws {
        directory = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("history-refresh-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        if let directory { try? FileManager.default.removeItem(at: directory) }
    }

    private var store: Muesli.SharedStore { Muesli.SharedStore(containerURL: directory) }

    func testBurstOfSaveRefreshesReadsTheHistoryOnce() async throws {
        let coordinator = DictationCoordinator(store: store)
        let counter = ReadCounter()
        let only = snapshot([result("One note", at: 1)])
        coordinator.historySnapshotLoader = {
            counter.bump()
            return only
        }

        for _ in 0..<25 { coordinator.requestHistoryRefresh() }
        await waitUntil { coordinator.dictationHistory.count == 1 }

        XCTAssertEqual(coordinator.dictationHistory.map(\.text), ["One note"])
        XCTAssertEqual(counter.count, 1, "25 back-to-back refreshes must cost one history read")
    }

    func testSaveDuringAnInFlightReadTriggersOneMoreRead() async throws {
        let coordinator = DictationCoordinator(store: store)
        let counter = ReadCounter()
        let started = ReadGate()
        let release = ReadGate()
        let first = snapshot([result("One note", at: 1)])
        let second = snapshot([result("Two notes", at: 2), result("One note", at: 1)])
        coordinator.historySnapshotLoader = {
            let read = counter.bump()
            if read == 1 {
                started.open()
                release.wait()
            }
            return read == 1 ? first : second
        }

        coordinator.requestHistoryRefresh()
        await started.waitAsync()
        coordinator.requestHistoryRefresh()
        release.open()
        await waitUntil { coordinator.dictationHistory.count == 2 }

        XCTAssertEqual(coordinator.dictationHistory.map(\.text), ["Two notes", "One note"])
        XCTAssertEqual(counter.count, 2)
    }

    func testMidReadMutationSkipsApplyingTheSupersededSnapshot() async throws {
        let coordinator = DictationCoordinator(store: store)
        let counter = ReadCounter()
        let started1 = ReadGate()
        let release1 = ReadGate()
        let started2 = ReadGate()
        let release2 = ReadGate()
        let stale = snapshot([result("Stale", at: 1)])
        let fresh = snapshot([result("Fresh", at: 2)])
        coordinator.historySnapshotLoader = {
            let read = counter.bump()
            if read == 1 {
                started1.open()
                release1.wait()
                return stale
            }
            started2.open()
            release2.wait()
            return fresh
        }

        coordinator.requestHistoryRefresh()
        await started1.waitAsync()
        coordinator.requestHistoryRefresh()
        release1.open()
        await started2.waitAsync()
        XCTAssertTrue(coordinator.dictationHistory.isEmpty, "stale snapshot must not be applied once a newer refresh is queued")

        release2.open()
        await waitUntil { coordinator.dictationHistory.map(\.text) == ["Fresh"] }
        XCTAssertEqual(counter.count, 2)
    }

    func testNoOpRefreshKeepsThePublishedHistoryAndRevision() throws {
        try store.saveResult(result("Saved note", at: 10))
        let coordinator = DictationCoordinator(store: store)
        let revision = coordinator.voiceNoteHistoryPresentation.revision

        coordinator.refreshHistory()
        coordinator.refreshHistory()

        XCTAssertEqual(coordinator.dictationHistory.map(\.text), ["Saved note"])
        XCTAssertEqual(coordinator.voiceNoteHistoryPresentation.revision, revision)
    }

    func testSyncRefreshSupersedesStaleInFlightDetachedRead() async throws {
        let coordinator = DictationCoordinator(store: store)
        let counter = ReadCounter()
        let started = ReadGate()
        let release = ReadGate()
        let stale = snapshot([result("Stale", at: 1)])
        let fresh = snapshot([result("Fresh", at: 2), result("Stale", at: 1)])
        coordinator.historySnapshotLoader = {
            let read = counter.bump()
            if read == 1 {
                started.open()
                release.wait()
                return stale
            }
            return fresh
        }

        coordinator.requestHistoryRefresh()
        await started.waitAsync()
        coordinator.refreshHistory()
        XCTAssertEqual(coordinator.dictationHistory.map(\.text), ["Fresh", "Stale"])

        release.open()
        try? await Task.sleep(for: .milliseconds(30))
        XCTAssertEqual(coordinator.dictationHistory.map(\.text), ["Fresh", "Stale"])
    }

    private func waitUntil(_ condition: @MainActor () -> Bool, timeout: TimeInterval = 2) async {
        let deadline = ContinuousClock.now + .seconds(timeout)
        while !condition() && ContinuousClock.now < deadline {
            try? await Task.sleep(for: .milliseconds(5))
        }
    }

    private func result(_ text: String, at offset: TimeInterval) -> Muesli.DictationResult {
        Muesli.DictationResult(
            requestID: UUID(),
            text: text,
            createdAt: Date(timeIntervalSinceReferenceDate: offset),
            engineIdentifier: "test"
        )
    }

    private func snapshot(_ history: [Muesli.DictationResult]) -> Muesli.SharedStoreHistorySnapshot {
        Muesli.SharedStoreHistorySnapshot(
            deletedResultSessionIDs: [],
            history: history,
            sessions: [],
            transcripts: []
        )
    }
}

private final class ReadCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var reads = 0

    var count: Int {
        lock.lock()
        defer { lock.unlock() }
        return reads
    }

    @discardableResult
    func bump() -> Int {
        lock.lock()
        defer { lock.unlock() }
        reads += 1
        return reads
    }
}

/// Holds the first history read open so the test can save while it is in flight.
private final class ReadGate: @unchecked Sendable {
    private let semaphore = DispatchSemaphore(value: 0)

    func wait() { semaphore.wait() }
    func open() { semaphore.signal() }

    func waitAsync() async {
        while !tryWait() {
            try? await Task.sleep(for: .milliseconds(5))
        }
    }

    private func tryWait() -> Bool {
        semaphore.wait(timeout: .now()) == .success
    }
}
