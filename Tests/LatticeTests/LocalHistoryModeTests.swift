import Foundation
import Testing
@testable import Lattice
import CLatticeTestSQLite

@Model final class V2HistoryEntry {
    var title: String = ""
    var body: String = ""
    var seq: Int = 0

    init(title: String = "", body: String = "", seq: Int = 0) {
        self.title = title
        self.body = body
        self.seq = seq
    }
}

@Suite("LocalHistoryMode Tests")
final class LocalHistoryModeTests: BaseTest {

    private func sqliteInt64(_ url: URL, sql: String) throws -> Int64 {
        var db: OpaquePointer?
        #expect(sqlite3_open_v2(url.path, &db, SQLITE_OPEN_READONLY, nil) == SQLITE_OK)
        defer { if let db { sqlite3_close(db) } }
        var stmt: OpaquePointer?
        #expect(sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK)
        defer { if let stmt { sqlite3_finalize(stmt) } }
        #expect(sqlite3_step(stmt) == SQLITE_ROW)
        return sqlite3_column_int64(stmt, 0)
    }

    @Test func configurationDefaultsAndSyncV1AutoPromotion() throws {
        let url = testTemporaryDirectory.appending(path: "v2_cfg_\(UUID().uuidString).sqlite")
        let native = Lattice.Configuration(fileURL: url)
        #expect(native.localHistory == .boundedHeaderRing(maxRows: 8_192))
        #expect(native.localHistoryWasCustomized == false)
        #expect(native.effectiveLocalHistory == .boundedHeaderRing(maxRows: 8_192))

        // Sync v1 WSS config without explicit localHistory auto-promotes to .fullAuditLog
        let v1Wss = Lattice.Configuration(
            fileURL: url,
            authorizationToken: "tok",
            wssEndpoint: URL(string: "wss://sync.example.invalid")!
        )
        #expect(v1Wss.localHistoryWasCustomized == false)
        #expect(v1Wss.effectiveLocalHistory == .fullAuditLog)

        // Explicit localHistory override is respected even when wssEndpoint is set
        let v1ExplicitNone = Lattice.Configuration(
            fileURL: url,
            authorizationToken: "tok",
            wssEndpoint: URL(string: "wss://sync.example.invalid")!,
            localHistory: .none
        )
        #expect(v1ExplicitNone.localHistoryWasCustomized == true)
        #expect(v1ExplicitNone.effectiveLocalHistory == .none)

        // Equatable / Hashable distinguish LocalHistoryMode
        let full = Lattice.Configuration(fileURL: url, localHistory: .fullAuditLog)
        let none = Lattice.Configuration(fileURL: url, localHistory: .none)
        #expect(full != none)
        #expect(full != native)
        #expect(Set([native, full, none]).count == 3)
    }

    @Test func boundedHeaderRingCapsAuditLogRowsAndStoresEmptyPayloads() throws {
        let url = testTemporaryDirectory.appending(path: "v2_ring_\(UUID().uuidString).sqlite")
        defer { try? Lattice.delete(for: .init(fileURL: url)) }

        let lattice = try Lattice(
            V2HistoryEntry.self,
            configuration: .init(fileURL: url, localHistory: .boundedHeaderRing(maxRows: 16))
        )
        defer { lattice.close() }

        for i in 0..<40 {
            try lattice.add(V2HistoryEntry(
                title: "Item \(i)",
                body: String(repeating: "payload-bytes-", count: 30),
                seq: i
            ))
        }
        lattice.checkpoint()

        let auditCount = try sqliteInt64(url, sql: "SELECT COUNT(*) FROM AuditLog")
        #expect(auditCount > 0)
        #expect(auditCount <= 16)

        // Every retained AuditLog row must have empty header-only changedFields ('{}')
        let nonEmptyPayloads = try sqliteInt64(
            url,
            sql: "SELECT COUNT(*) FROM AuditLog WHERE changedFields != '{}'"
        )
        #expect(nonEmptyPayloads == 0)

        // Ring pruning trigger is installed
        let ringTriggers = try sqliteInt64(
            url,
            sql: "SELECT COUNT(*) FROM sqlite_master WHERE type='trigger' AND name='_lattice_audit_header_ring_prune'"
        )
        #expect(ringTriggers == 1)
    }

    @Test func localHistoryNoneInstallsZeroAuditTriggersAndWritesZeroAuditRows() async throws {
        let url = testTemporaryDirectory.appending(path: "v2_none_\(UUID().uuidString).sqlite")
        defer { try? Lattice.delete(for: .init(fileURL: url)) }

        let lattice = try Lattice(
            V2HistoryEntry.self,
            configuration: .init(fileURL: url, localHistory: .none)
        )
        defer { lattice.close() }

        final class EventBox: @unchecked Sendable {
            private let lock = NSLock()
            private var items: [CollectionChange] = []
            func append(_ c: CollectionChange) { lock.lock(); items.append(c); lock.unlock() }
            var count: Int { lock.lock(); defer { lock.unlock() }; return items.count }
        }
        let observed = EventBox()
        let token = lattice.observe(V2HistoryEntry.self) { change in
            observed.append(change)
        }
        defer { token.cancel() }

        for i in 0..<10 {
            let entry = V2HistoryEntry(title: "NoAudit \(i)", body: "text", seq: i)
            try lattice.add(entry)
            if i == 0 {
                entry.title = "Updated"
                _ = lattice.delete(entry)
            }
        }
        lattice.checkpoint()

        let auditTriggers = try sqliteInt64(
            url,
            sql: "SELECT COUNT(*) FROM sqlite_master WHERE type='trigger' AND (name LIKE 'Audit%Insert' OR name LIKE 'AuditLog_Update_%' OR name LIKE 'Audit%Delete' OR name = '_lattice_audit_header_ring_prune')"
        )
        #expect(auditTriggers == 0)

        let auditRows = try sqliteInt64(url, sql: "SELECT COUNT(*) FROM AuditLog")
        #expect(auditRows == 0)

        // Same-process observers still fire when localHistory == .none
        let deadline = ContinuousClock.now + .seconds(2)
        while ContinuousClock.now < deadline {
            if observed.count >= 10 { break }
            try await Task.sleep(for: .milliseconds(20))
        }
        #expect(observed.count >= 10)
    }

    @Test func fullAuditLogRetainsFullChangedFieldsAndNoRingTrigger() throws {
        let url = testTemporaryDirectory.appending(path: "v2_full_\(UUID().uuidString).sqlite")
        defer { try? Lattice.delete(for: .init(fileURL: url)) }

        let lattice = try Lattice(
            V2HistoryEntry.self,
            configuration: .init(fileURL: url, localHistory: .fullAuditLog)
        )
        defer { lattice.close() }

        try lattice.add(V2HistoryEntry(title: "FullPayload", body: "complete body", seq: 42))
        lattice.checkpoint()

        let ringTriggers = try sqliteInt64(
            url,
            sql: "SELECT COUNT(*) FROM sqlite_master WHERE type='trigger' AND name='_lattice_audit_header_ring_prune'"
        )
        #expect(ringTriggers == 0)

        let logs = lattice.objects(AuditLog.self).snapshot()
        #expect(logs.count == 1)
        #expect(!logs[0].changedFields.isEmpty)
    }
}
